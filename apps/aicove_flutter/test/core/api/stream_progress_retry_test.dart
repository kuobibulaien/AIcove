import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aicove_agent_kernel/aicove_agent_kernel.dart';
import 'package:aicove_flutter/src/core/api/agent_api.dart';
import 'package:aicove_flutter/src/core/api/request_control.dart';
import 'package:aicove_flutter/src/core/app_logger.dart';
import 'package:aicove_flutter/src/core/utils/message_formatter.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_send_api_runner.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_types.dart';
import 'package:aicove_flutter/src/features/observability/trace_store.dart';
import 'package:aicove_flutter/src/features/settings/app_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class _FakeHttpClient extends http.BaseClient {
  _FakeHttpClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest request) _handler;
  int requestCount = 0;
  int abortedCount = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    requestCount++;
    if (request case http.Abortable(:final abortTrigger?)) {
      unawaited(abortTrigger.then((_) => abortedCount++));
    }
    return _handler(request);
  }
}

Future<SendMessageRichResult> _sendStream(
  _FakeHttpClient client, {
  Duration timeout = const Duration(milliseconds: 90),
  void Function(String delta)? onTextDelta,
}) {
  final api = AgentApiClient(client: client, timeout: timeout);
  return api.sendMessageRichStream(
    agentId: 'default',
    sessionId: 'preset_nahida',
    modelFullId: 'openai:gpt-4o-mini',
    messages: const [
      {'role': 'user', 'content': 'hello'},
    ],
    userText: 'hello',
    providerApiKey: 'test-key',
    onTextDelta: onTextDelta,
    turnId: 'msg_test',
    traceId: 'tr_test',
    roundIndex: 1,
  );
}

ApiConfig _kernelConfig({int modelTimeoutSeconds = 1}) {
  const modelRef = 'openai:gpt-4o-mini';
  return ApiConfig(
    modelFullId: modelRef,
    messages: const [
      {'role': 'user', 'content': 'hello'},
    ],
    providerApiBase: 'https://api.openai.com/v1',
    providerApiKey: 'test-key',
    customConfig: const <String, dynamic>{},
    settings: AppSettings(
      ttsEnabled: false,
      defaultModelName: modelRef,
      defaultPersonaPrompt: '',
      modelList: const <String>[modelRef],
      allKnownModels: const <String>[modelRef],
      modelDisplayNames: const <String, String>{},
      modelTypes: const <String, String>{},
      modelConfigs: const <String, ModelConfig>{},
      apiKey: '',
      apiBaseUrl: 'https://api.openai.com/v1',
      imageGenerationEnabled: false,
      maxFileUploadMB: 10,
      contextWindowTokens: 272000,
      customModels: const <CustomModel>[],
      providers: const <ProviderAuth>[
        ProviderAuth(
          id: 'openai',
          apiKeys: <String>['test-key'],
          apiBaseUrl: 'https://api.openai.com/v1',
        ),
      ],
      modelProviderMap: const <String, String>{
        modelRef: 'openai',
        'gpt-4o-mini': 'openai',
      },
      backendApiKey: '',
      messageChunkingEnabled: false,
      messageFormatConfig: const MessageFormatConfig(),
      textScaleFactor: 1.0,
      uiScaleFactor: 1.0,
      imagePreviewScale: 1.0,
      autoReplySettings: const AutoReplySettings(),
      globalBackgroundColor: GlobalBackgroundColor.white,
      chatBackgroundColor: ChatBackgroundColor.defaultColor,
      isDarkMode: false,
      useSystemTheme: true,
      accentColor: 'FC96AA',
      hideUserAvatar: true,
      defaultChatModels: const <String>[modelRef],
      callFlowSettings: CallFlowSettings(
        modelTimeoutSeconds: modelTimeoutSeconds,
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AppLogger.clear();
    TraceStore.instance.debugResetForTest();
  });

  test('SSE heartbeats and whitespace cannot mask firstProgress timeout', () async {
    final body = StreamController<List<int>>();
    late Timer heartbeatTimer;
    final client = _FakeHttpClient((_) async {
      heartbeatTimer = Timer.periodic(const Duration(milliseconds: 15), (_) {
        if (!body.isClosed) {
          body.add(utf8.encode(': keep-alive\n\n'));
          body.add(utf8.encode('data: {"choices":[{"delta":{"content":"   "}}]}\n\n'));
        }
      });
      return http.StreamedResponse(body.stream, 200);
    });
    addTearDown(() async {
      heartbeatTimer.cancel();
      await body.close();
    });

    final sw = Stopwatch()..start();
    await expectLater(
      _sendStream(client, timeout: const Duration(milliseconds: 90)),
      throwsA(
        isA<ModelTimeoutException>().having(
          (e) => e.kind,
          'kind',
          ModelTimeoutKind.firstProgress,
        ),
      ),
    );
    sw.stop();
    expect(sw.elapsedMilliseconds, lessThan(400));
    expect(client.abortedCount, 1);

    final timeoutLog = AppLogger.entries.value.lastWhere(
      (e) =>
          e.metadata?['category'] == 'modelTransport' &&
          e.metadata?['event'] == 'timeout',
    );
    expect(timeoutLog.metadata?['timeoutKind'], 'firstProgress');
    expect(timeoutLog.metadata?['heartbeats'], greaterThan(0));
  });

  test('headers and first meaningful progress share the initial timeout T', () async {
    final body = StreamController<List<int>>();
    late Timer heartbeatTimer;
    final client = _FakeHttpClient((_) async {
      await Future<void>.delayed(const Duration(milliseconds: 70));
      heartbeatTimer = Timer.periodic(const Duration(milliseconds: 15), (_) {
        if (!body.isClosed) {
          body.add(utf8.encode(': ping\n\n'));
        }
      });
      return http.StreamedResponse(body.stream, 200);
    });
    addTearDown(() async {
      heartbeatTimer.cancel();
      await body.close();
    });

    final sw = Stopwatch()..start();
    await expectLater(
      _sendStream(client, timeout: const Duration(milliseconds: 120)),
      throwsA(
        isA<ModelTimeoutException>().having(
          (e) => e.kind,
          'kind',
          ModelTimeoutKind.firstProgress,
        ),
      ),
    );
    sw.stop();
    // Should time out around 120ms from dispatch, NOT 70 + 120 = 190ms.
    expect(sw.elapsedMilliseconds, lessThan(175));
  });

  test('continuous visible text output outlives timeout T without false timeout', () async {
    final body = StreamController<List<int>>();
    final client = _FakeHttpClient((_) async {
      unawaited(() async {
        for (var i = 0; i < 6; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          body.add(
            utf8.encode(
              'data: {"choices":[{"delta":{"content":"chunk$i "}}]}\n\n',
            ),
          );
        }
        body.add(utf8.encode('data: [DONE]\n\n'));
        await body.close();
      }());
      return http.StreamedResponse(body.stream, 200);
    });

    final result = await _sendStream(
      client,
      timeout: const Duration(milliseconds: 90),
    );
    expect(result.text, contains('chunk5'));
  });

  test('pure reasoning without substantive output stops at reasoningLimit (2*T)', () async {
    final body = StreamController<List<int>>();
    late Timer reasoningTimer;
    final client = _FakeHttpClient((_) async {
      reasoningTimer = Timer.periodic(const Duration(milliseconds: 20), (_) {
        if (!body.isClosed) {
          body.add(
            utf8.encode(
              'data: {"choices":[{"delta":{"reasoning_content":"thinking..."}}]}\n\n',
            ),
          );
        }
      });
      return http.StreamedResponse(body.stream, 200);
    });
    addTearDown(() async {
      reasoningTimer.cancel();
      await body.close();
    });

    final sw = Stopwatch()..start();
    await expectLater(
      _sendStream(client, timeout: const Duration(milliseconds: 80)),
      throwsA(
        isA<ModelTimeoutException>().having(
          (e) => e.kind,
          'kind',
          ModelTimeoutKind.reasoningLimit,
        ),
      ),
    );
    sw.stop();
    // Survives past T (80ms) because reasoning is flowing, stops around 2*T (160ms).
    expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(130));
    expect(sw.elapsedMilliseconds, lessThan(450));
  });

  test('stream finishes immediately on [DONE] even if server keeps socket open', () async {
    final body = StreamController<List<int>>();
    addTearDown(body.close);
    final client = _FakeHttpClient((_) async {
      unawaited(() async {
        body.add(
          utf8.encode('data: {"choices":[{"delta":{"content":"hi"}}]}\n\n'),
        );
        body.add(utf8.encode('data: [DONE]\n\n'));
        // Deliberately do NOT close body.
      }());
      return http.StreamedResponse(body.stream, 200);
    });

    final result = await _sendStream(
      client,
      timeout: const Duration(seconds: 5),
    ).timeout(const Duration(milliseconds: 300));
    expect(result.text, 'hi');
  });

  test('response.reasoning.delta is never misclassified as visible text', () async {
    final visible = <String>[];
    final client = _FakeHttpClient((_) async {
      final sse = [
        'data: {"type":"response.reasoning.delta","delta":"internal thought"}\n\n',
        'data: {"type":"response.output_text.delta","delta":"visible answer"}\n\n',
        'data: [DONE]\n\n',
      ].join();
      return http.StreamedResponse(Stream.value(utf8.encode(sse)), 200);
    });

    final result = await _sendStream(
      client,
      timeout: const Duration(seconds: 5),
      onTextDelta: visible.add,
    );
    expect(result.reasoning, 'internal thought');
    expect(result.text, 'visible answer');
    expect(visible.join(), 'visible answer');
  });

  test('stream firstProgress timeout falls back once to non-stream and succeeds', () async {
    final requestedStreams = <bool>[];
    final timeouts = <Duration>[];
    final hangingBody = StreamController<List<int>>();
    addTearDown(hangingBody.close);

    final runner = ChatSendApiRunner.withAgentClientFactory(
      agentClientFactory: (timeout) {
        timeouts.add(timeout);
        return AgentApiClient(
          timeout: timeout,
          client: _FakeHttpClient((request) async {
            final raw = utf8.decode((request as http.Request).bodyBytes);
            final body = jsonDecode(raw) as Map<String, dynamic>;
            final isStream = body['stream'] == true;
            requestedStreams.add(isStream);
            if (isStream) {
              hangingBody.add(utf8.encode(': keep-alive\n\n'));
              return http.StreamedResponse(hangingBody.stream, 200);
            }
            return http.StreamedResponse(
              Stream.value(
                utf8.encode(
                  jsonEncode({
                    'choices': [
                      {
                        'message': {'content': 'recovered via non-stream'},
                      },
                    ],
                  }),
                ),
              ),
              200,
            );
          }),
        );
      },
    );

    var fallbackCalled = false;
    final result = await runner.executeApiCall(
      config: _kernelConfig(modelTimeoutSeconds: 1),
      sessionId: 'preset_nahida',
      userText: 'hello',
      responseProcessors: const [],
      enableStreaming: true,
      onStreamingFallback: () => fallbackCalled = true,
      cancellation: KernelCancellation(),
    );

    expect(result.replyText, 'recovered via non-stream');
    expect(fallbackCalled, isTrue);
    expect(requestedStreams, [true, false]);
    // Second client received remaining budget <= 1s (T=1s -> extra=0.5s -> remaining ~0.5s).
    expect(timeouts.length, 2);
    expect(timeouts.last, lessThanOrEqualTo(const Duration(seconds: 1)));
  });

  test('disconnect after visible text does not reset, retry, or fall back', () async {
    var calls = 0;
    var resetCount = 0;
    var fallbackCount = 0;
    final visible = <String>[];

    final runner = ChatSendApiRunner.withAgentClientFactory(
      agentClientFactory: (timeout) => AgentApiClient(
        timeout: timeout,
        client: _FakeHttpClient((_) async {
          calls++;
          Stream<List<int>> partialThenDrop() async* {
            yield utf8.encode(
              'data: {"choices":[{"delta":{"content":"half reply"}}]}\n\n',
            );
            throw const SocketException('connection lost mid-stream');
          }

          return http.StreamedResponse(partialThenDrop(), 200);
        }),
      ),
    );

    await expectLater(
      runner.executeApiCall(
        config: _kernelConfig(modelTimeoutSeconds: 5),
        sessionId: 'preset_nahida',
        userText: 'hello',
        responseProcessors: const [],
        enableStreaming: true,
        onStreamTextDelta: visible.add,
        onStreamTextReset: () => resetCount++,
        onStreamingFallback: () => fallbackCount++,
        cancellation: KernelCancellation(),
      ),
      throwsA(isA<SocketException>()),
    );

    expect(calls, 1);
    expect(resetCount, 0);
    expect(fallbackCount, 0);
    expect(visible.join(), 'half reply');
  });

  test('permanent HTTP 401 does not fall back to a second non-stream request', () async {
    var calls = 0;
    var fallbackCount = 0;

    final runner = ChatSendApiRunner.withAgentClientFactory(
      agentClientFactory: (timeout) => AgentApiClient(
        timeout: timeout,
        client: _FakeHttpClient((_) async {
          calls++;
          return http.StreamedResponse(
            Stream.value(utf8.encode('{"error":{"message":"invalid key"}}')),
            401,
          );
        }),
      ),
    );

    await expectLater(
      runner.executeApiCall(
        config: _kernelConfig(modelTimeoutSeconds: 5),
        sessionId: 'preset_nahida',
        userText: 'hello',
        responseProcessors: const [],
        enableStreaming: true,
        onStreamingFallback: () => fallbackCount++,
        cancellation: KernelCancellation(),
      ),
      throwsA(isA<ModelHttpException>()),
    );

    expect(calls, 1);
    expect(fallbackCount, 0);
  });
}
