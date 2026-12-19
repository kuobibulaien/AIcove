part of 'agent_api.dart';

class _AgentApiStreamSupport {
  const _AgentApiStreamSupport(this._owner);

  static const int _maxStoredStreamEventsDebug = 360;
  static const int _maxStoredStreamEventsRelease = 120;

  final AgentApiClient _owner;

  http.Client get _client => _owner._client;
  Duration get timeout => _owner.timeout;

  Future<SendMessageRichResult> sendMessageRichStream({
    required String agentId,
    required String sessionId,
    required String modelFullId,
    required List<Map<String, dynamic>> messages,
    required String userText,
    double? temperature,
    double? topP,
    String? token,
    String? providerApiBase,
    String? providerApiKey,
    Map<String, dynamic>? customConfig,
    List<Map<String, dynamic>>? tools,
    ProviderChatRequestOptions? requestOptions,
    void Function(String delta)? onTextDelta,
    void Function()? onToolCallsDetected,
    void Function(List<ToolCall> Function() snapshot)? onToolCallProgress,
    TraceLogger? trace,
    String? turnId,
    int? roundIndex,
    String? traceId,
  }) async {
    final logger = trace ??
        AppLogger.startTrace('API流式调用',
            source: 'AgentApiClient', traceId: traceId);
    final directTrace = logger.startChild('直连流式请求');

    final trimmedBase = providerApiBase?.trim();
    final trimmedKey = providerApiKey?.trim();
    if (trimmedKey == null || trimmedKey.isEmpty) {
      directTrace.error('Missing providerApiKey for direct stream');
      directTrace.end(additionalMessage: '直连流式失败');
      if (trace == null) {
        logger.end(additionalMessage: '直连流式调用失败');
      }
      throw StateError('Missing providerApiKey for direct stream');
    }

    _PreparedChatRequest prepare({bool includeStreamUsage = true}) =>
        _owner._prepareChatRequest(
          modelFullId: modelFullId,
          messages: messages,
          userText: userText,
          providerApiKey: trimmedKey,
          temperature: temperature,
          topP: topP,
          token: token,
          providerApiBase: trimmedBase,
          customConfig: customConfig,
          tools: tools,
          requestOptions: requestOptions,
          streaming: true,
          allowAuthorizationFallback: true,
          includeStreamUsage: includeStreamUsage,
        );
    var preparedRequest = prepare();
    final provider = preparedRequest.provider;
    final adapter = preparedRequest.adapter;
    final adapterName = adapter.name;
    final isOpenAiStream = adapterName == 'openai' || adapterName == 'minimax';
    final isGeminiStream = adapterName == 'gemini';
    final isClaudeStream = adapterName == 'claude';
    if (!isOpenAiStream && !isGeminiStream && !isClaudeStream) {
      directTrace.error('provider stream unsupported', metadata: {
        'provider': provider,
        'adapter': adapterName,
      });
      directTrace.end(additionalMessage: '直连流式失败');
      if (trace == null) {
        logger.end(additionalMessage: '直连流式调用失败');
      }
      throw UnsupportedError(
        'Streaming is only supported for OpenAI-compatible, Gemini, and Claude providers',
      );
    }

    final endpoint = preparedRequest.endpoint;
    final requestUri = preparedRequest.requestUri;
    final endpointForLogs = preparedRequest.endpointForLogs;
    final chatMessages = preparedRequest.chatMessages;
    var logRequestBodyJson = preparedRequest.logRequestBodyJson;
    final logContextJson = preparedRequest.logContextJson;
    final headers = preparedRequest.headers;
    var requestDiagnostics = preparedRequest.requestDiagnostics;
    final round = roundIndex ?? 0;

    await _owner._recordRoundRequestBuilt(
      traceId: traceId,
      sessionId: sessionId,
      turnId: turnId,
      roundIndex: round,
      modelFullId: modelFullId,
      messagesCount: chatMessages.length,
      toolsCount: tools?.length ?? 0,
      streaming: true,
    );

    directTrace.info('发送直连流式请求', metadata: {
      'endpoint': endpointForLogs,
      'model': modelFullId,
      'messagesCount': chatMessages.length,
      'hasTools': tools != null && tools.isNotEmpty,
      'toolsCount': tools?.length ?? 0,
    });

    final sw = Stopwatch()..start();
    final outerCancellation = RequestControl.cancellation;
    outerCancellation?.throwIfCancelled();
    var attemptCancellation = KernelCancellation();
    void bindOuterCancellation(KernelCancellation target) {
      if (outerCancellation == null) return;
      if (outerCancellation.isCancelled) {
        target.cancel();
      } else {
        unawaited(outerCancellation.whenCancelled.then((_) => target.cancel()));
      }
    }
    bindOuterCancellation(attemptCancellation);
    ModelTimeoutException? streamTimeoutError;
    _ModelTransportLog newTransport() => _ModelTransportLog(
      traceId: traceId ?? logger.traceId,
      turnId: turnId,
      round: round,
      streaming: true,
      timeout: timeout,
      cancellation: outerCancellation,
      onProgressTimeout: (error) {
        streamTimeoutError ??= error;
        attemptCancellation.cancel();
      },
    );
    var transport = newTransport();
    Future<http.StreamedResponse> send() => RequestControl.run(
      attemptCancellation,
      () {
        final request = RequestControl.request('POST', requestUri)
          ..headers.addAll(headers)
          ..bodyBytes = preparedRequest.requestBodyBytes;
        return transport.send(_client, request);
      },
    );
    final requestSentAt = await _owner._recordModelRequestSent(
      traceId: traceId,
      sessionId: sessionId,
      turnId: turnId,
      roundIndex: round,
      endpointForLogs: endpointForLogs,
      provider: provider,
      streaming: true,
    );

    final requestId =
        '${traceId ?? turnId ?? sessionId}:$round:${requestSentAt.microsecondsSinceEpoch}';
    final text = StringBuffer();
    final reasoning = StringBuffer();
    final toolAggregator = _StreamingToolCallAggregator();
    final anthropicToolAggregator = _AnthropicStreamingToolUseAggregator();
    final geminiToolAggregator = _GeminiStreamingFunctionCallAggregator();
    TokenUsage? usage;
    final claudeUsageFields = <String, dynamic>{};
    int? responseStatus;
    var usageRecorded = false;
    List<ToolCall> buildToolCalls() => switch (adapterName) {
      'claude' => anthropicToolAggregator.build(),
      'gemini' => geminiToolAggregator.build(),
      _ => toolAggregator.build(),
    };
    Future<void> recordUsage() async {
      if (usageRecorded ||
          responseStatus == null ||
          responseStatus < 200 ||
          responseStatus >= 300) {
        return;
      }
      usage ??= TokenUsage.estimate(
        messages: chatMessages,
        tools: tools,
        outputText: text.toString(),
        reasoningText: reasoning.toString(),
        toolCalls: buildToolCalls(),
      );
      await TokenUsageLedger.instance.recordHttpRound(
        requestId: requestId,
        providerId: provider,
        model: preparedRequest.model,
        usage: usage!,
        occurredAt: requestSentAt,
        conversationId:
            TokenUsageCaptureScope.current?.conversationId ?? sessionId,
        turnId: turnId,
        roundIndex: roundIndex,
        durationMs: sw.elapsedMilliseconds,
      );
      usageRecorded = true;
    }

    var traceResponseRecorded = false;
    var apiLogRecorded = false;
    try {
      var response = await send();
      String? rejectedBody;
      if (preparedRequest.autoInjectedStreamUsage &&
          (response.statusCode == 400 || response.statusCode == 422)) {
        rejectedBody = utf8.decode(await modelTransportRequest(
          () => http.ByteStream(transport.watch(response.stream, buffered: true))
              .toBytes().timeout(timeout),
        ));
        transport.complete();
        final lower = rejectedBody.toLowerCase();
        if (lower.contains('stream_options') ||
            lower.contains('include_usage')) {
          AgentApiClient._unsupportedStreamUsage.add(
            AgentApiClient._streamUsageKey(endpoint, preparedRequest.model),
          );
          preparedRequest = prepare(includeStreamUsage: false);
          logRequestBodyJson = preparedRequest.logRequestBodyJson;
          requestDiagnostics = preparedRequest.requestDiagnostics;
          streamTimeoutError = null;
          attemptCancellation = KernelCancellation();
          bindOuterCancellation(attemptCancellation);
          transport = newTransport();
          response = await send();
          rejectedBody = null;
        }
      }
      responseStatus = response.statusCode;
      final responseContentType =
          response.headers['content-type']?.toLowerCase() ?? '';
      final usesGeminiJsonBody = isGeminiStream &&
          responseContentType.contains('application/json') &&
          !responseContentType.contains('text/event-stream');
      final httpError = response.statusCode < 200 || response.statusCode >= 300;
      final responseBytes = http.ByteStream(transport.watch(
        response.stream,
        buffered: httpError || usesGeminiJsonBody,
      ));
      if (httpError) {
        final errBody = rejectedBody ?? utf8.decode(
          await modelTransportRequest(() => responseBytes.toBytes().timeout(timeout)),
        );
        transport.complete();
        sw.stop();
        final payloadRef = await _owner._buildApiPayloadRef(
          sessionId: sessionId,
          turnId: turnId,
          roundIndex: roundIndex,
          eventType: 'round_stream',
          now: DateTime.now(),
          traceId: traceId,
          stage: TraceStage.modelStreamAggregated.value,
          payload: {
            'rawContext': logContextJson,
            'rawRequestBody': logRequestBodyJson,
            'rawResponseBody': errBody,
          },
        );
        int? traceEventSeq;
        if (traceId != null) {
          final traceEvent = await TraceStore.instance.record(
            traceId: traceId,
            sessionId: sessionId,
            turnId: turnId,
            roundIndex: round,
            stage: TraceStage.modelStreamAggregated,
            status: TraceEventStatus.failed,
            source: 'AgentApiClient',
            startedAt: requestSentAt,
            endedAt: DateTime.now(),
            durationMs: sw.elapsedMilliseconds,
            payloadRef: payloadRef,
            meta: {
              'statusCode': response.statusCode,
              'responseSnippet': ApiLogger.safeSnippet(errBody, max: 800),
            },
          );
          traceEventSeq = traceEvent.eventSeq;
          traceResponseRecorded = true;
        }
        ApiLogger.add(ApiLogEntry(
          time: DateTime.now(),
          method: 'POST',
          url: endpoint,
          status: response.statusCode,
          durationMs: sw.elapsedMilliseconds,
          requestBody: preparedRequest.requestBodySnippet,
          responseBody: ApiLogger.safeSnippet(errBody),
          ok: false,
          rawContext: logContextJson,
          rawRequestBody: logRequestBodyJson,
          rawResponseBody: errBody,
          sessionId: sessionId,
          turnId: turnId,
          roundIndex: roundIndex,
          eventType: 'round_stream',
          stage: TraceStage.modelStreamAggregated.value,
          stageStatus: TraceEventStatus.failed.value,
          source: 'AgentApiClient',
          eventSeq: traceEventSeq,
          payloadRef: payloadRef,
        ));
        apiLogRecorded = true;
        directTrace.error('直连流式请求失败(非2xx)', metadata: {
          'statusCode': response.statusCode,
          'responseBody': ApiLogger.safeSnippet(errBody, max: 2000),
          ...requestDiagnostics,
        });
        throw modelRequestFailure(ModelHttpException(response.statusCode, errBody,
          retryAfter: ModelHttpException.parseRetryAfter(response.headers['retry-after'])));
      }

      final geminiThoughtAggregator = _GeminiStreamingThoughtPartAggregator();
      final textDeltaNormalizer = _StreamingTextDeltaNormalizer();
      var done = false;
      var toolCallsObserved = false;
      // Last finish reason the provider streamed; null when it sent none.
      String? rawFinishReason;
      final dataLines = <String>[];
      final rawStreamEvents = <Object?>[];
      final streamEventStats = <String, int>{'total': 0, 'dropped': 0};

      void emitTextDelta(String delta) {
        if (delta.isEmpty) return;
        final normalized = textDeltaNormalizer.normalize(delta);
        if (normalized.isEmpty) return;
        text.write(normalized);
        transport.text(
          normalized.length,
          meaningful: normalized.trim().isNotEmpty,
        );
        onTextDelta?.call(normalized);
      }

      void emitReasoningDelta(String delta) {
        if (delta.isEmpty) return;
        reasoning.write(delta);
        transport.reasoning(
          delta.length,
          meaningful: delta.trim().isNotEmpty,
        );
      }

      void markToolCallsObserved() {
        transport.tool();
        if (toolCallsObserved) return;
        toolCallsObserved = true;
        onToolCallsDetected?.call();
      }

      void consumeToolCalls(dynamic rawCalls) {
        if (rawCalls is List) {
          if (rawCalls.isEmpty) return;
          final meaningful = toolAggregator.consumeToolCalls(rawCalls);
          if (!meaningful) return;
          onToolCallProgress?.call(toolAggregator.build);
          markToolCallsObserved();
        }
      }

      void consumeLegacyFunctionCall(dynamic rawCall) {
        if (rawCall is Map) {
          final meaningful = toolAggregator.consumeLegacyFunctionCall(rawCall);
          if (!meaningful) return;
          onToolCallProgress?.call(toolAggregator.build);
          markToolCallsObserved();
        }
      }

      void consumeGeminiCandidate(Map<String, dynamic> candidate) {
        final rawContent = candidate['content'];
        if (rawContent is! Map) return;
        final content =
            Map<String, dynamic>.from(rawContent.cast<String, dynamic>());
        final rawParts = content['parts'];
        if (rawParts is! List) return;
        for (final rawPart in rawParts) {
          if (rawPart is! Map) continue;
          final part =
              Map<String, dynamic>.from(rawPart.cast<String, dynamic>());
          final isThoughtPart = _isGeminiThoughtPart(part);
          if (isThoughtPart) {
            geminiThoughtAggregator.consumePart(part);
          }
          final textPart = _extractStreamingText(part['text']);
          if (textPart.isNotEmpty) {
            if (isThoughtPart) {
              emitReasoningDelta(textPart);
            } else {
              emitTextDelta(textPart);
            }
          }
          final rawFunctionCall = part['functionCall'] ?? part['function_call'];
          if (rawFunctionCall is Map) {
            final functionCall = Map<String, dynamic>.from(
              rawFunctionCall.cast<String, dynamic>(),
            );
            geminiToolAggregator.consumeFunctionCall(
              functionCall,
              thoughtSignature: part['thoughtSignature']?.toString() ??
                  part['thought_signature']?.toString(),
            );
            onToolCallProgress?.call(geminiToolAggregator.buildPartial);
            markToolCallsObserved();
          }
        }
      }

      void handleDecodedEventMap(Map<String, dynamic> evt) {
        if (evt['type'] == 'ping') transport.heartbeat();
        if (isClaudeStream) {
          final start = evt['message'];
          final rawUsage =
              evt['usage'] ?? (start is Map ? start['usage'] : null);
          if (rawUsage is Map) {
            for (final entry in rawUsage.entries) {
              if (entry.value != null) {
                claudeUsageFields[entry.key.toString()] = entry.value;
              }
            }
            usage = TokenUsage.fromClaudeUsage(claudeUsageFields) ?? usage;
          }
        } else {
          usage = _parseHttpUsage(adapterName, evt) ?? usage;
        }
        final rootError = evt['error'];
        if (rootError != null) {
          final message = rootError is Map
              ? rootError['message']?.toString() ??
                  jsonEncode(Map<String, dynamic>.from(
                    rootError.cast<String, dynamic>(),
                  ))
              : rootError.toString();
          throw modelRequestFailure(Exception('SSE error: $message'));
        }

        if (isClaudeStream) {
          final eventType = evt['type']?.toString() ?? '';
          if (anthropicToolAggregator.consumeEvent(evt)) {
            markToolCallsObserved();
          }

          if (eventType == 'message_delta') {
            final messageDelta = evt['delta'];
            if (messageDelta is Map && messageDelta['stop_reason'] != null) {
              rawFinishReason = messageDelta['stop_reason'].toString();
            }
          }
          if (eventType == 'content_block_delta') {
            final rawDelta = evt['delta'];
            if (rawDelta is Map) {
              final delta =
                  Map<String, dynamic>.from(rawDelta.cast<String, dynamic>());
              final deltaType = delta['type']?.toString() ?? '';
              if (deltaType == 'text_delta') {
                final textDelta = _extractStreamingText(delta['text']);
                if (textDelta.isNotEmpty) {
                  emitTextDelta(textDelta);
                }
              } else if (deltaType == 'thinking_delta') {
                final reasoningDelta = _extractStreamingText(delta['thinking']);
                if (reasoningDelta.isNotEmpty) {
                  emitReasoningDelta(reasoningDelta);
                }
              }
            }
          } else if (eventType == 'error') {
            final error = evt['error'];
            final message = error is Map
                ? error['message']?.toString() ?? 'unknown stream error'
                : 'unknown stream error';
            throw modelRequestFailure(Exception('SSE error: $message'));
          } else if (eventType == 'message_stop') {
            done = true;
            transport.doneMarker();
          }
          return;
        }

        if (isGeminiStream) {
          var geminiConsumed = false;
          final candidates = evt['candidates'];
          if (candidates is List && candidates.isNotEmpty) {
            geminiConsumed = true;
            for (final rawCandidate in candidates) {
              if (rawCandidate is! Map) continue;
              final candidate = Map<String, dynamic>.from(
                  rawCandidate.cast<String, dynamic>());
              rawFinishReason =
                  candidate['finishReason']?.toString() ?? rawFinishReason;
              consumeGeminiCandidate(candidate);
            }
          }

          final rawFunctionCall = evt['functionCall'] ?? evt['function_call'];
          if (rawFunctionCall is Map) {
            geminiConsumed = true;
            final functionCall = Map<String, dynamic>.from(
              rawFunctionCall.cast<String, dynamic>(),
            );
            geminiToolAggregator.consumeFunctionCall(
              functionCall,
              thoughtSignature: evt['thoughtSignature']?.toString() ??
                  evt['thought_signature']?.toString(),
            );
            onToolCallProgress?.call(geminiToolAggregator.buildPartial);
            markToolCallsObserved();
          }

          if (geminiConsumed) {
            return;
          }
        }

        var handledChoice = false;
        var emittedTextFromChoices = false;
        final choices = evt['choices'];
        if (choices is List && choices.isNotEmpty) {
          final first = choices.first;
          if (first is Map) {
            handledChoice = true;
            final choice =
                Map<String, dynamic>.from(first.cast<String, dynamic>());
            rawFinishReason =
                choice['finish_reason']?.toString() ?? rawFinishReason;
            final delta = choice['delta'];
            final message = choice['message'];

            var emittedTextFromDelta = false;
            var emittedReasoningFromDelta = false;
            if (delta is Map) {
              final deltaMap =
                  Map<String, dynamic>.from(delta.cast<String, dynamic>());
              final textDelta = _extractStreamingText(deltaMap['content']);
              if (textDelta.isNotEmpty) {
                emitTextDelta(textDelta);
                emittedTextFromDelta = true;
                emittedTextFromChoices = true;
              }
              final reasoningDelta =
                  _extractStreamingText(deltaMap['reasoning_content']);
              if (reasoningDelta.isNotEmpty) {
                emitReasoningDelta(reasoningDelta);
                emittedReasoningFromDelta = true;
              }
              consumeToolCalls(deltaMap['tool_calls']);
              consumeLegacyFunctionCall(deltaMap['function_call']);
            }

            if (!emittedTextFromDelta && message is Map) {
              final messageMap =
                  Map<String, dynamic>.from(message.cast<String, dynamic>());
              final fallbackText = _extractStreamingText(messageMap['content']);
              if (fallbackText.isNotEmpty) {
                emitTextDelta(fallbackText);
                emittedTextFromChoices = true;
              }
              if (!emittedReasoningFromDelta) {
                final fallbackReasoning =
                    _extractStreamingText(messageMap['reasoning_content']);
                if (fallbackReasoning.isNotEmpty) {
                  emitReasoningDelta(fallbackReasoning);
                }
              }
              consumeToolCalls(messageMap['tool_calls']);
              consumeLegacyFunctionCall(messageMap['function_call']);
            } else if (message is Map) {
              final messageMap =
                  Map<String, dynamic>.from(message.cast<String, dynamic>());
              if (!emittedReasoningFromDelta) {
                final fallbackReasoning =
                    _extractStreamingText(messageMap['reasoning_content']);
                if (fallbackReasoning.isNotEmpty) {
                  emitReasoningDelta(fallbackReasoning);
                }
              }
              consumeToolCalls(messageMap['tool_calls']);
              consumeLegacyFunctionCall(messageMap['function_call']);
            }
          }
        }

        consumeToolCalls(evt['tool_calls']);
        consumeLegacyFunctionCall(evt['function_call']);
        final rootReasoningContent =
            _extractStreamingText(evt['reasoning_content']);
        if (rootReasoningContent.isNotEmpty) {
          emitReasoningDelta(rootReasoningContent);
        }

        final eventType = evt['type']?.toString() ?? '';
        if (eventType == 'response.reasoning.delta' ||
            eventType == 'response.reasoning_text.delta') {
          final rootReasoningDelta = _extractStreamingText(evt['delta']);
          if (rootReasoningDelta.isNotEmpty) {
            emitReasoningDelta(rootReasoningDelta);
          }
          return;
        }

        if (eventType == 'response.output_text.delta') {
          if (!emittedTextFromChoices) {
            final rootDelta = _extractStreamingText(evt['delta']);
            if (rootDelta.isNotEmpty) {
              emitTextDelta(rootDelta);
            }
          }
        } else if (!handledChoice || !emittedTextFromChoices) {
          final rootDelta = _extractStreamingText(evt['delta']);
          if (rootDelta.isNotEmpty) {
            emitTextDelta(rootDelta);
          } else {
            final rootContent = _extractStreamingText(evt['content']);
            if (rootContent.isNotEmpty) {
              emitTextDelta(rootContent);
            }
          }
        }
      }

      void handleEventPayload(String payload) {
        final trimmed = payload.trim();
        if (trimmed.isEmpty) return;
        if (trimmed == '[DONE]') {
          _appendStreamEvent(
            rawStreamEvents,
            '[DONE]',
            stats: streamEventStats,
            preserveOnOverflow: true,
          );
          done = true;
          transport.doneMarker();
          return;
        }

        dynamic decoded;
        try {
          decoded = jsonDecode(trimmed);
          _appendStreamEvent(rawStreamEvents, decoded, stats: streamEventStats);
        } catch (_) {
          _appendStreamEvent(
            rawStreamEvents,
            {
              '_raw': trimmed,
              '_parseError': true,
            },
            stats: streamEventStats,
          );
          return;
        }

        if (decoded is Map) {
          handleDecodedEventMap(
            Map<String, dynamic>.from(decoded.cast<String, dynamic>()),
          );
          return;
        }

        if (decoded is List) {
          for (final item in decoded) {
            if (item is! Map) continue;
            handleDecodedEventMap(
              Map<String, dynamic>.from(item.cast<String, dynamic>()),
            );
          }
        }
      }

      void flushEvent() {
        if (dataLines.isEmpty || done) {
          dataLines.clear();
          return;
        }
        final payload = dataLines.join('\n');
        dataLines.clear();
        handleEventPayload(payload);
      }

      if (usesGeminiJsonBody) {
        final rawBody = utf8.decode(
          await modelTransportRequest(() => responseBytes.toBytes().timeout(timeout)),
        );
        handleEventPayload(rawBody);
      } else {
        final lines = responseBytes
            .transform(utf8.decoder)
            .transform(const LineSplitter());
        final iterator = StreamIterator<String>(lines);
        final cancelSub = attemptCancellation.whenCancelled.then(
          (_) => iterator.cancel(),
        );
        try {
          while (await iterator.moveNext()) {
            final line = iterator.current;
            if (done) break;
            if (line.isEmpty) {
              flushEvent();
              if (done) break;
              continue;
            }
            if (line.startsWith(':')) {
              transport.heartbeat();
              continue;
            }
            if (line.startsWith('event:')) continue;
            if (line.startsWith('data:')) {
              dataLines.add(line.substring(5).trimLeft());
              continue;
            }
            final trimmedLine = line.trimLeft();
            if (trimmedLine.startsWith('{') || trimmedLine.startsWith('[')) {
              dataLines.add(trimmedLine);
              continue;
            }
          }
          if (streamTimeoutError != null &&
              outerCancellation?.isCancelled != true) {
            throw streamTimeoutError!;
          }
          outerCancellation?.throwIfCancelled();
          flushEvent();
        } finally {
          unawaited(cancelSub);
          await iterator.cancel();
        }
      }

      transport.complete();
      sw.stop();
      final builtToolCalls = buildToolCalls();
      await recordUsage();
      final finalText = text.toString();
      final finalReasoning = reasoning.toString();
      final hiddenThoughtParts = switch (adapterName) {
        'gemini' => geminiThoughtAggregator.build(),
        _ => const <Map<String, dynamic>>[],
      };
      final synthesizedRawResponse = switch (adapterName) {
        'claude' => _buildAnthropicStreamRawResponse(
            text: finalText,
            toolCalls: builtToolCalls,
          ),
        'gemini' => _buildGeminiStreamRawResponse(
            text: finalText,
            toolCalls: builtToolCalls,
            hiddenThoughtParts: hiddenThoughtParts,
          ),
        _ => _buildOpenAiStreamRawResponse(
            text: finalText,
            reasoning: finalReasoning,
            toolCalls: builtToolCalls,
          ),
      };
      final streamStats = _buildStreamEventStats(
        rawStreamEvents,
        streamEventStats,
      );
      final rawResponseBodyForLog = jsonEncode({
        'streamEvents': rawStreamEvents,
        if (streamStats != null) 'streamEventStats': streamStats,
      });
      final payloadRef = await _owner._buildApiPayloadRef(
        sessionId: sessionId,
        turnId: turnId,
        roundIndex: roundIndex,
        eventType: 'round_stream',
        now: DateTime.now(),
        traceId: traceId,
        stage: TraceStage.modelStreamAggregated.value,
        payload: {
          'rawContext': logContextJson,
          'rawRequestBody': logRequestBodyJson,
          'rawResponseBody': rawResponseBodyForLog,
          'rawToolCalls': _owner._encodeToolCalls(builtToolCalls),
        },
      );
      int? traceEventSeq;
      if (traceId != null) {
        final traceEvent = await TraceStore.instance.record(
          traceId: traceId,
          sessionId: sessionId,
          turnId: turnId,
          roundIndex: round,
          stage: TraceStage.modelStreamAggregated,
          source: 'AgentApiClient',
          startedAt: requestSentAt,
          endedAt: DateTime.now(),
          durationMs: sw.elapsedMilliseconds,
          payloadRef: payloadRef,
          meta: {
            'statusCode': response.statusCode,
            'toolCalls': builtToolCalls.length,
            'textLength': finalText.length,
            ..._usageMetadata(usage),
          },
        );
        traceEventSeq = traceEvent.eventSeq;
        traceResponseRecorded = true;
      }
      ApiLogger.add(ApiLogEntry(
        time: DateTime.now(),
        method: 'POST',
        url: endpoint,
        status: response.statusCode,
        durationMs: sw.elapsedMilliseconds,
        requestBody: preparedRequest.requestBodySnippet,
        responseBody: '[stream]',
        ok: true,
        inputTokens: usage?.inputTokens,
        outputTokens: usage?.outputTokens,
        cachedInputTokens: usage?.cachedInputTokens,
        cacheWriteTokens: usage?.cacheWriteTokens,
        reasoningTokens: usage?.reasoningTokens,
        usageEstimated: usage?.isEstimated,
        rawContext: logContextJson,
        rawAiResponse: finalText,
        rawRequestBody: logRequestBodyJson,
        rawResponseBody: rawResponseBodyForLog,
        rawToolCalls: _owner._encodeToolCalls(builtToolCalls),
        sessionId: sessionId,
        turnId: turnId,
        roundIndex: roundIndex,
        eventType: 'round_stream',
        stage: TraceStage.modelStreamAggregated.value,
        stageStatus: TraceEventStatus.success.value,
        source: 'AgentApiClient',
        eventSeq: traceEventSeq,
        payloadRef: payloadRef,
      ));
      apiLogRecorded = true;

      directTrace.info('直连流式响应成功', metadata: {
        'textLength': finalText.length,
        'reasoningLength': finalReasoning.length,
        'toolCalls': builtToolCalls.length,
      });
      directTrace.end(additionalMessage: '直连流式调用完成');
      if (trace == null) logger.end();

      return SendMessageRichResult(
        text: finalText,
        usage: usage,
        toolResults: const <Map<String, dynamic>>[],
        toolCalls: builtToolCalls,
        hiddenThoughtParts: hiddenThoughtParts,
        rawResponse: synthesizedRawResponse,
        rawFinishReason: rawFinishReason,
        reasoning: finalReasoning,
      );
    } catch (e) {
      final effectiveError =
          streamTimeoutError != null && outerCancellation?.isCancelled != true
              ? streamTimeoutError!
              : e;
      transport.fail(effectiveError);
      sw.stop();
      if (usage != null || text.isNotEmpty || reasoning.isNotEmpty ||
          buildToolCalls().isNotEmpty) {
        await recordUsage();
      }
      Map<String, dynamic>? catchPayloadRef;
      int? catchTraceEventSeq;
      if (traceId != null && !traceResponseRecorded) {
        catchPayloadRef = await _owner._buildApiPayloadRef(
          sessionId: sessionId,
          turnId: turnId,
          roundIndex: roundIndex,
          eventType: 'round_stream',
          now: DateTime.now(),
          traceId: traceId,
          stage: TraceStage.modelStreamAggregated.value,
          payload: {
            'rawContext': logContextJson,
            'rawRequestBody': logRequestBodyJson,
            'error': effectiveError.toString(),
          },
        );
        final traceEvent = await TraceStore.instance.record(
          traceId: traceId,
          sessionId: sessionId,
          turnId: turnId,
          roundIndex: round,
          stage: TraceStage.modelStreamAggregated,
          status: TraceEventStatus.failed,
          source: 'AgentApiClient',
          payloadRef: catchPayloadRef,
          meta: {'error': effectiveError.toString(), ..._usageMetadata(usage)},
        );
        catchTraceEventSeq = traceEvent.eventSeq;
        traceResponseRecorded = true;
      }
      if (!apiLogRecorded) {
        catchPayloadRef ??= await _owner._buildApiPayloadRef(
          sessionId: sessionId,
          turnId: turnId,
          roundIndex: roundIndex,
          eventType: 'round_stream',
          now: DateTime.now(),
          traceId: traceId,
          stage: TraceStage.modelStreamAggregated.value,
          payload: {
            'rawContext': logContextJson,
            'rawRequestBody': logRequestBodyJson,
            'error': effectiveError.toString(),
          },
        );
        ApiLogger.add(ApiLogEntry(
          time: DateTime.now(),
          method: 'POST',
          url: endpoint,
          status: responseStatus,
          inputTokens: usage?.inputTokens,
          outputTokens: usage?.outputTokens,
          cachedInputTokens: usage?.cachedInputTokens,
          cacheWriteTokens: usage?.cacheWriteTokens,
          reasoningTokens: usage?.reasoningTokens,
          usageEstimated: usage?.isEstimated,
          durationMs: sw.elapsedMilliseconds,
          requestBody: preparedRequest.requestBodySnippet,
          responseBody: ApiLogger.safeSnippet(effectiveError.toString()),
          ok: false,
          rawContext: logContextJson,
          rawRequestBody: logRequestBodyJson,
          rawResponseBody: jsonEncode({'error': effectiveError.toString()}),
          sessionId: sessionId,
          turnId: turnId,
          roundIndex: roundIndex,
          eventType: 'round_stream',
          stage: TraceStage.modelStreamAggregated.value,
          stageStatus: TraceEventStatus.failed.value,
          source: 'AgentApiClient',
          eventSeq: catchTraceEventSeq,
          payloadRef: catchPayloadRef,
        ));
        apiLogRecorded = true;
      }
      directTrace.error('直连流式请求失败', metadata: {
        'error': effectiveError.toString(),
        ...requestDiagnostics,
      });
      directTrace.end(additionalMessage: '直连流式失败');
      if (trace == null) {
        logger.end(additionalMessage: '直连流式调用失败');
      }
      if (!identical(effectiveError, e)) {
        throw effectiveError;
      }
      rethrow;
    }
  }

  int _maxStoredStreamEvents() =>
      kDebugMode ? _maxStoredStreamEventsDebug : _maxStoredStreamEventsRelease;

  void _appendStreamEvent(
    List<Object?> events,
    Object? event, {
    required Map<String, int> stats,
    bool preserveOnOverflow = false,
  }) {
    stats['total'] = (stats['total'] ?? 0) + 1;
    final maxEvents = _maxStoredStreamEvents();
    if (events.length >= maxEvents) {
      stats['dropped'] = (stats['dropped'] ?? 0) + 1;
      if (preserveOnOverflow && events.isNotEmpty) {
        events[events.length - 1] = event;
      }
      return;
    }
    events.add(event);
  }

  Map<String, dynamic>? _buildStreamEventStats(
    List<Object?> events,
    Map<String, int> stats,
  ) {
    final total = stats['total'] ?? events.length;
    final dropped = stats['dropped'] ?? 0;
    if (dropped <= 0 && total <= events.length) return null;
    return <String, dynamic>{
      'total': total,
      'captured': events.length,
      'dropped': dropped,
      'maxCaptured': _maxStoredStreamEvents(),
    };
  }

  Map<String, dynamic> _buildOpenAiStreamRawResponse({
    required String text,
    required String reasoning,
    required List<ToolCall> toolCalls,
  }) {
    final assistantMessage = <String, dynamic>{
      'role': 'assistant',
      'content': text.isEmpty ? null : text,
      if (reasoning.isNotEmpty) 'reasoning_content': reasoning,
      if (toolCalls.isNotEmpty)
        'tool_calls': [
          for (final call in toolCalls) call.toOpenAIFormat(),
        ],
    };
    return <String, dynamic>{
      'choices': [
        {'message': assistantMessage}
      ],
    };
  }

  Map<String, dynamic> _buildGeminiStreamRawResponse({
    required String text,
    required List<ToolCall> toolCalls,
    required List<Map<String, dynamic>> hiddenThoughtParts,
  }) {
    final parts = <Map<String, dynamic>>[
      for (final part in hiddenThoughtParts) Map<String, dynamic>.from(part),
    ];
    if (text.isNotEmpty) {
      parts.add({'text': text});
    }
    for (final call in toolCalls) {
      final functionCall = <String, dynamic>{
        'name': call.name,
        'args': call.arguments,
      };
      final id = call.id.trim();
      if (id.isNotEmpty) {
        functionCall['id'] = id;
      }
      parts.add({
        'functionCall': functionCall,
        if (call.thoughtSignature != null)
          'thoughtSignature': call.thoughtSignature,
      });
    }
    return <String, dynamic>{
      'candidates': [
        {
          'content': {
            'role': 'model',
            'parts': parts,
          },
        }
      ],
    };
  }

  Map<String, dynamic> _buildAnthropicStreamRawResponse({
    required String text,
    required List<ToolCall> toolCalls,
  }) {
    final content = <Map<String, dynamic>>[];
    if (text.isNotEmpty) {
      content.add({
        'type': 'text',
        'text': text,
      });
    }
    for (var i = 0; i < toolCalls.length; i++) {
      final call = toolCalls[i];
      final id = call.id.trim().isEmpty ? 'toolu_stream_${i + 1}' : call.id;
      content.add({
        'type': 'tool_use',
        'id': id,
        'name': call.name,
        'input': call.arguments,
      });
    }
    return <String, dynamic>{
      'role': 'assistant',
      'content': content,
    };
  }
}

class _StreamingToolCallAggregator {
  final Map<int, _StreamingToolCallState> _toolCallsByIndex = {};
  final Map<String, int> _toolCallIndexById = {};
  int _nextImplicitIndex = 0;
  _StreamingToolCallState? _legacyFunctionCall;

  bool consumeToolCalls(List<dynamic> rawCalls) {
    var meaningful = false;
    for (var position = 0; position < rawCalls.length; position++) {
      final item = rawCalls[position];
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item.cast<String, dynamic>());
      final index = _resolveIndex(map, fallbackPosition: position);
      final state =
          _toolCallsByIndex.putIfAbsent(index, () => _StreamingToolCallState());
      if (state.consume(map)) {
        meaningful = true;
      }
      final id = map['id']?.toString().trim() ?? '';
      if (id.isNotEmpty) {
        _toolCallIndexById[id] = index;
      }
      if (index >= _nextImplicitIndex) {
        _nextImplicitIndex = index + 1;
      }
    }
    return meaningful;
  }

  bool consumeLegacyFunctionCall(Map<dynamic, dynamic> rawCall) {
    final map = Map<String, dynamic>.from(rawCall.cast<String, dynamic>());
    final state = _legacyFunctionCall ??= _StreamingToolCallState();
    return state.consumeLegacy(map);
  }

  List<ToolCall> build() {
    final calls = <ToolCall>[
      for (final entry
          in _toolCallsByIndex.entries.toList()
            ..sort((a, b) => a.key.compareTo(b.key)))
        entry.value.buildToolCall(fallbackIndex: entry.key + 1),
    ];
    if (calls.isNotEmpty) return calls;
    if (_legacyFunctionCall == null) return const <ToolCall>[];
    return <ToolCall>[
      _legacyFunctionCall!.buildToolCall(fallbackIndex: 1),
    ];
  }

  int _resolveIndex(
    Map<String, dynamic> rawCall, {
    required int fallbackPosition,
  }) {
    final explicit = rawCall['index'];
    if (explicit is num) return explicit.toInt();

    final id = rawCall['id']?.toString().trim() ?? '';
    if (id.isNotEmpty) {
      final existing = _toolCallIndexById[id];
      if (existing != null) return existing;
      final assigned = _nextImplicitIndex++;
      _toolCallIndexById[id] = assigned;
      return assigned;
    }

    return fallbackPosition;
  }
}

class _StreamingToolCallState {
  String? _thoughtSignature;
  String _id = '';
  String _name = '';
  final StringBuffer _arguments = StringBuffer();

  bool consume(Map<String, dynamic> rawCall) {
    var meaningful = false;
    _thoughtSignature ??= ToolCall.readThoughtSignature(rawCall);
    final id = rawCall['id']?.toString().trim() ?? '';
    if (id.isNotEmpty) {
      _id = id;
      meaningful = true;
    }

    final function = rawCall['function'];
    if (function is Map) {
      final map = Map<String, dynamic>.from(function.cast<String, dynamic>());
      final namePart = map['name']?.toString() ?? '';
      if (namePart.isNotEmpty) {
        if (_name != namePart) {
          _name = _name.isEmpty ? namePart : '$_name$namePart';
        }
        if (namePart.trim().isNotEmpty) meaningful = true;
      }
      final argsPart = map['arguments']?.toString() ?? '';
      if (argsPart.isNotEmpty) {
        _arguments.write(argsPart);
        if (argsPart.trim().isNotEmpty) meaningful = true;
      }
      return meaningful;
    }

    final namePart =
        rawCall['name']?.toString() ?? rawCall['tool_name']?.toString() ?? '';
    if (namePart.isNotEmpty) {
      if (_name != namePart) {
        _name = _name.isEmpty ? namePart : '$_name$namePart';
      }
      if (namePart.trim().isNotEmpty) meaningful = true;
    }
    final argsPart =
        rawCall['arguments']?.toString() ?? rawCall['args']?.toString() ?? '';
    if (argsPart.isNotEmpty) {
      _arguments.write(argsPart);
      if (argsPart.trim().isNotEmpty) meaningful = true;
    }
    return meaningful;
  }

  bool consumeLegacy(Map<String, dynamic> rawCall) {
    var meaningful = false;
    final namePart = rawCall['name']?.toString() ?? '';
    if (namePart.isNotEmpty) {
      if (_name != namePart) {
        _name = _name.isEmpty ? namePart : '$_name$namePart';
      }
      if (namePart.trim().isNotEmpty) meaningful = true;
    }
    final argsPart = rawCall['arguments']?.toString() ?? '';
    if (argsPart.isNotEmpty) {
      _arguments.write(argsPart);
      if (argsPart.trim().isNotEmpty) meaningful = true;
    }
    return meaningful;
  }

  ToolCall buildToolCall({required int fallbackIndex}) {
    return ToolCall(
      id: _id.isNotEmpty ? _id : 'stream_tool_call_$fallbackIndex',
      name: _name,
      arguments: _parseArguments(_arguments.toString()),
      rawArguments: _arguments.toString(),
      thoughtSignature: _thoughtSignature,
    );
  }

  Map<String, dynamic> _parseArguments(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const <String, dynamic>{};
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
    } catch (_) {}
    return <String, dynamic>{'_raw': trimmed};
  }
}

class _AnthropicStreamingToolUseAggregator {
  final Map<int, _AnthropicStreamingToolUseState> _statesByIndex = {};

  // Only the current tool fragment counts as progress, not later pings.
  bool consumeEvent(Map<String, dynamic> event) {
    final type = event['type']?.toString() ?? '';
    if (type == 'content_block_start') {
      final index = (event['index'] as num?)?.toInt();
      final rawBlock = event['content_block'];
      if (index == null || rawBlock is! Map) return false;
      final block = Map<String, dynamic>.from(rawBlock.cast<String, dynamic>());
      if (block['type']?.toString() != 'tool_use') return false;
      final state = _statesByIndex.putIfAbsent(
        index,
        _AnthropicStreamingToolUseState.new,
      );
      state.consumeStart(block);
      return true;
    }

    if (type == 'content_block_delta') {
      final index = (event['index'] as num?)?.toInt();
      final rawDelta = event['delta'];
      if (index == null || rawDelta is! Map) return false;
      final delta = Map<String, dynamic>.from(rawDelta.cast<String, dynamic>());
      if (delta['type']?.toString() != 'input_json_delta') return false;
      final state = _statesByIndex.putIfAbsent(
        index,
        _AnthropicStreamingToolUseState.new,
      );
      final partial = delta['partial_json']?.toString() ?? '';
      state.appendPartialJson(partial);
      return true;
    }
    return false;
  }

  List<ToolCall> build() {
    final results = <ToolCall>[];
    final indices = _statesByIndex.keys.toList()..sort();
    for (final index in indices) {
      final state = _statesByIndex[index];
      if (state == null || !state.hasToolName) continue;
      results.add(state.toToolCall(index));
    }
    return results;
  }
}

class _AnthropicStreamingToolUseState {
  String _id = '';
  String _name = '';
  Map<String, dynamic>? _seedInput;
  final StringBuffer _partialJson = StringBuffer();

  bool get hasToolName => _name.trim().isNotEmpty;

  void consumeStart(Map<String, dynamic> block) {
    final id = block['id']?.toString().trim() ?? '';
    if (id.isNotEmpty) {
      _id = id;
    }
    final name = block['name']?.toString().trim() ?? '';
    if (name.isNotEmpty) {
      _name = name;
    }
    final rawInput = block['input'];
    if (rawInput is Map) {
      _seedInput = Map<String, dynamic>.from(rawInput.cast<String, dynamic>());
    }
  }

  void appendPartialJson(String partial) {
    if (partial.isEmpty) return;
    _partialJson.write(partial);
  }

  ToolCall toToolCall(int index) {
    final rawPartial = _partialJson.toString().trim();
    final parsedArgs =
        _parseJsonObject(rawPartial) ?? _seedInput ?? <String, dynamic>{};
    final id = _id.trim().isNotEmpty ? _id : 'toolu_stream_${index + 1}';
    return ToolCall(
      id: id,
      name: _name,
      arguments: parsedArgs,
    );
  }

  Map<String, dynamic>? _parseJsonObject(String raw) {
    if (raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      if (decoded is Map) {
        return decoded.map(
          (key, value) => MapEntry(key.toString(), value),
        );
      }
    } catch (_) {
      return <String, dynamic>{'_raw': raw};
    }
    return null;
  }
}

class _GeminiStreamingFunctionCallAggregator {
  final List<ToolCall> _calls = <ToolCall>[];
  final Map<String, int> _callIndexBySignature = <String, int>{};
  final Map<int, _GeminiPartialFunctionCall> _partialCalls = {};
  final Map<String, int> _partialIndexById = {};
  int? _activePartialIndex;

  void consumeFunctionCall(
    Map<String, dynamic> rawCall, {
    String? thoughtSignature,
  }) {
    final name =
        rawCall['name']?.toString().trim() ??
        rawCall['functionName']?.toString().trim() ??
        '';
    final id = rawCall['id']?.toString().trim() ?? '';
    final knownPartial = id.isEmpty ? null : _partialIndexById[id];
    if (rawCall['willContinue'] == true ||
        rawCall['partialArgs'] is List ||
        knownPartial != null ||
        (name.isEmpty && _activePartialIndex != null)) {
      var index = knownPartial ?? _activePartialIndex;
      if (name.isNotEmpty &&
          (index == null ||
              _partialCalls[index]!.name != name ||
              (id.isNotEmpty && _partialCalls[index]!.id != id))) {
        index = _calls.length;
        _calls.add(ToolCall(id: id, name: name, arguments: const {}));
        _partialCalls[index] = _GeminiPartialFunctionCall(
          name,
          id.isEmpty ? 'gemini_tool_call_${index + 1}' : id,
        );
        if (id.isNotEmpty) _partialIndexById[id] = index;
      }
      if (index == null) return;
      _partialCalls[index]!.consume(rawCall, thoughtSignature);
      _activePartialIndex = rawCall['willContinue'] == true ? index : null;
      return;
    }
    _activePartialIndex = null;
    if (name.isEmpty) return;

    final arguments = _parseArguments(rawCall['args'] ?? rawCall['arguments']);
    final callKey = '$name:${jsonEncode(arguments)}';
    final existingIndex = _callIndexBySignature[callKey];
    if (existingIndex != null) {
      final existing = _calls[existingIndex];
      _calls[existingIndex] = ToolCall(
        id: existing.id.isNotEmpty ? existing.id : id,
        name: existing.name,
        arguments: existing.arguments,
        thoughtSignature: existing.thoughtSignature ?? thoughtSignature,
        rawArguments: existing.rawArguments,
      );
      return;
    }

    _callIndexBySignature[callKey] = _calls.length;
    _calls.add(
      ToolCall(
        id: id.isNotEmpty ? id : 'gemini_tool_call_${_calls.length + 1}',
        name: name,
        arguments: arguments,
        thoughtSignature: thoughtSignature,
        rawArguments: (rawCall['args'] ?? rawCall['arguments']) is String
            ? (rawCall['args'] ?? rawCall['arguments']) as String
            : null,
      ),
    );
  }

  List<ToolCall> buildPartial() => [
    for (final call in _partialCalls.values)
      if (call.hasPartialArgs) call.build(),
  ];

  List<ToolCall> build() => [
    for (var i = 0; i < _calls.length; i++)
      _partialCalls[i]?.build() ?? _calls[i],
  ];

  Map<String, dynamic> _parseArguments(dynamic rawArgs) {
    if (rawArgs is Map<String, dynamic>) {
      return Map<String, dynamic>.from(rawArgs);
    }
    if (rawArgs is Map) {
      return rawArgs.map((key, value) => MapEntry(key.toString(), value));
    }
    if (rawArgs is String && rawArgs.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawArgs);
        if (decoded is Map<String, dynamic>) {
          return decoded;
        }
        if (decoded is Map) {
          return decoded.map((key, value) => MapEntry(key.toString(), value));
        }
      } catch (_) {
        return <String, dynamic>{'_raw': rawArgs};
      }
    }
    return <String, dynamic>{};
  }
}

/// Buffers Gemini's named opening and anonymous argument fragments until EOF.
class _GeminiPartialFunctionCall {
  _GeminiPartialFunctionCall(this.name, this.id);
  final String name;
  final String id;
  final Map<String, dynamic> arguments = {};
  final StringBuffer raw = StringBuffer();
  String? signature;
  bool hasPartialArgs = false;

  void consume(Map<String, dynamic> call, String? thoughtSignature) {
    signature ??= thoughtSignature;
    final args = call['args'];
    if (args is Map) arguments.addAll(Map<String, dynamic>.from(args));
    if (args is String) raw.write(args);
    final fragments = call['partialArgs'];
    if (fragments is! List) return;
    hasPartialArgs = true;
    for (final fragment in fragments.whereType<Map>()) {
      final path = fragment['jsonPath'];
      final value = fragment['stringValue'];
      // B1 only needs the complete top-level content string. Empty markers
      // finish the argument without adding text or replacing prior fragments.
      if (path == r'$.content' && value is String) {
        arguments['content'] = '${arguments['content'] ?? ''}$value';
      }
    }
  }

  ToolCall build() {
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw.toString());
        if (decoded is Map) {
          arguments.addAll(Map<String, dynamic>.from(decoded));
        }
      } catch (_) {
        /* The transport decoder recovers truncated JSON. */
      }
    }
    return ToolCall(
      id: id,
      name: name,
      arguments: Map.of(arguments),
      rawArguments: raw.isEmpty ? null : raw.toString(),
      thoughtSignature: signature,
    );
  }
}

class _GeminiStreamingThoughtPartAggregator {
  final List<Map<String, dynamic>> _parts = <Map<String, dynamic>>[];

  void consumePart(Map<String, dynamic> rawPart) {
    if (!_isGeminiThoughtPart(rawPart)) return;
    final part = Map<String, dynamic>.from(rawPart);
    if (_parts.isNotEmpty && _canMergeTrailingTextPart(_parts.last, part)) {
      final previousText = (_parts.last['text'] ?? '').toString();
      final nextText = (part['text'] ?? '').toString();
      _parts.last['text'] = '$previousText$nextText';
      return;
    }
    _parts.add(part);
  }

  List<Map<String, dynamic>> build() => <Map<String, dynamic>>[
        for (final part in _parts) Map<String, dynamic>.from(part),
      ];

  bool _canMergeTrailingTextPart(
    Map<String, dynamic> previous,
    Map<String, dynamic> next,
  ) {
    if (previous['text'] is! String || next['text'] is! String) {
      return false;
    }
    if (previous.containsKey('functionCall') ||
        previous.containsKey('function_call') ||
        next.containsKey('functionCall') ||
        next.containsKey('function_call')) {
      return false;
    }

    final previousKeys = previous.keys.toSet();
    final nextKeys = next.keys.toSet();
    if (previousKeys.length != nextKeys.length ||
        !previousKeys.containsAll(nextKeys)) {
      return false;
    }

    for (final key in previousKeys) {
      if (key == 'text') continue;
      if (previous[key] != next[key]) return false;
    }
    return true;
  }
}

class _StreamingTextDeltaNormalizer {
  String _fullText = '';

  String normalize(String incoming) {
    if (incoming.isEmpty) return '';

    if (_fullText.isEmpty) {
      _fullText = incoming;
      return incoming;
    }

    if (incoming == _fullText) {
      return '';
    }

    if (incoming.startsWith(_fullText)) {
      final suffix = incoming.substring(_fullText.length);
      _fullText = incoming;
      return suffix;
    }

    if (_fullText.endsWith(incoming)) {
      return '';
    }

    _fullText += incoming;
    return incoming;
  }
}

String _extractStreamingText(dynamic value) {
  if (value == null) return '';
  if (value is String) return value;

  if (value is Map) {
    final map = Map<String, dynamic>.from(value.cast<String, dynamic>());
    return _extractStreamingText(
      map['text'] ?? map['delta'] ?? map['content'],
    );
  }

  if (value is List) {
    final buffer = StringBuffer();
    for (final item in value) {
      final chunk = _extractStreamingText(item);
      if (chunk.isNotEmpty) {
        buffer.write(chunk);
      }
    }
    return buffer.toString();
  }

  return '';
}

bool _isGeminiThoughtPart(Map<String, dynamic> part) {
  final thought = part['thought'];
  if (thought is bool) return thought;
  return thought?.toString().trim().toLowerCase() == 'true';
}
