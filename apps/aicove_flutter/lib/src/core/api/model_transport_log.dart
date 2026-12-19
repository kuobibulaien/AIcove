part of 'agent_api.dart';

/// One operation per actual HTTP attempt (including stream_options fallback).
/// No request/response content, headers, URLs or exception messages.
class _ModelTransportLog {
  _ModelTransportLog({
    required this.traceId,
    required this.turnId,
    required this.round,
    required this.streaming,
    required this.timeout,
    this.cancellation,
    this.onProgressTimeout,
  });

  static int _next = 0;
  final String traceId;
  final String? turnId;
  final int round;
  final bool streaming;
  final Duration timeout;
  final KernelCancellation? cancellation;
  final void Function(ModelTimeoutException error)? onProgressTimeout;
  final _id =
      'http_${DateTime.now().microsecondsSinceEpoch}_${Isolate.current.hashCode}_${_next++}';
  final _clock = Stopwatch();
  static const _stallAfter = Duration(seconds: 30);
  Timer? _stallTimer;
  Timer? _progressTimeoutTimer;
  int? _progressSinceArmMs;
  int? _status, _lastByte, _lastText;
  int _bytes = 0, _heartbeats = 0, _textChars = 0, _reasoningChars = 0;
  bool _done = false, _tool = false, _closed = false;
  bool _hasMeaningfulProgress = false;
  bool _hasSubstantiveOutput = false;
  int _lastMeaningfulProgressMs = 0;
  ModelTimeoutKind? _timeoutKind;
  bool _atLineStart = true;
  bool _lineIsComment = false;
  bool _lineIsDataPayload = false;
  int? _partialPayloadMs;

  Future<http.StreamedResponse> send(
    http.Client client,
    http.Request request,
  ) async {
    _clock.start();
    _stallTimer = Timer(_stallAfter, _checkStall);
    (cancellation ?? RequestControl.cancellation)?.whenCancelled.then((_) {
      if (_timeoutKind == null) _finish('cancelled');
    });
    final response = await modelTransportRequest(() {
      final pending = client.send(request);
      _emit('dispatch');
      return pending.timeout(
        timeout,
        onTimeout: () => throw ModelTimeoutException(
          'Model response headers timed out',
          timeout,
          kind: ModelTimeoutKind.headers,
        ),
      );
    });
    _status = response.statusCode;
    _progress();
    _emit('headers');
    return response;
  }

  // Only move the deadline on useful data. Don't allocate a timer per token.
  int _progress() => _progressSinceArmMs = _clock.elapsedMilliseconds;

  void _recordMeaningfulProgress({required bool substantive}) {
    final nowMs = _progress();
    _hasMeaningfulProgress = true;
    _lastMeaningfulProgressMs = nowMs;
    if (substantive) {
      _hasSubstantiveOutput = true;
    }
  }

  void _armProgressWatchdog() {
    if (_closed || !streaming || onProgressTimeout == null) return;
    _progressTimeoutTimer?.cancel();
    final next = _nextProgressDeadline();
    if (next == null) return;
    final remainingMs = next.$1 - _clock.elapsedMilliseconds;
    if (remainingMs <= 0) {
      _fireProgressTimeout(next.$2);
      return;
    }
    _progressTimeoutTimer = Timer(
      Duration(milliseconds: remainingMs),
      _onProgressWatchdogTick,
    );
  }

  (int, ModelTimeoutKind)? _nextProgressDeadline() {
    final tMs = timeout.inMilliseconds;
    if (tMs <= 0) return (0, ModelTimeoutKind.firstProgress);
    final int idleDeadlineMs;
    final ModelTimeoutKind idleKind;
    if (!_hasMeaningfulProgress) {
      // Headers and first meaningful progress share the initial timeout T.
      idleDeadlineMs = tMs;
      idleKind = ModelTimeoutKind.firstProgress;
    } else {
      idleDeadlineMs = _lastMeaningfulProgressMs + tMs;
      idleKind = ModelTimeoutKind.progressIdle;
    }
    final effectiveIdleDeadlineMs =
        _partialPayloadMs != null && _partialPayloadMs! + tMs > idleDeadlineMs
        ? _partialPayloadMs! + tMs
        : idleDeadlineMs;
    if (_hasMeaningfulProgress && !_hasSubstantiveOutput) {
      final reasoningDeadlineMs = tMs * 2;
      if (reasoningDeadlineMs <= effectiveIdleDeadlineMs) {
        return (reasoningDeadlineMs, ModelTimeoutKind.reasoningLimit);
      }
    }
    return (effectiveIdleDeadlineMs, idleKind);
  }

  void _onProgressWatchdogTick() {
    if (_closed) return;
    final next = _nextProgressDeadline();
    if (next == null) return;
    final remainingMs = next.$1 - _clock.elapsedMilliseconds;
    if (remainingMs > 0) {
      _progressTimeoutTimer = Timer(
        Duration(milliseconds: remainingMs),
        _onProgressWatchdogTick,
      );
      return;
    }
    _fireProgressTimeout(next.$2);
  }

  void _fireProgressTimeout(ModelTimeoutKind kind) {
    if (_closed) return;
    _timeoutKind = kind;
    final duration =
        kind == ModelTimeoutKind.reasoningLimit ? timeout * 2 : timeout;
    final error = modelRequestFailure(
      ModelTimeoutException(
        'Model stream timed out (${kind.name})',
        duration,
        kind: kind,
      ),
    );
    fail(error);
    onProgressTimeout?.call(error);
  }

  void _checkStall() {
    final last = _progressSinceArmMs;
    if (last != null) {
      _progressSinceArmMs = null;
      final remaining =
          _stallAfter -
          Duration(milliseconds: _clock.elapsedMilliseconds - last);
      if (remaining > Duration.zero) {
        _stallTimer = Timer(remaining, _checkStall);
        return;
      }
    }
    // One snapshot per HTTP attempt, even if output resumes and stops again.
    _emit('stalled');
  }

  void _scanStreamChunkForPartialPayload(List<int> chunk) {
    var sawNewline = false;
    for (final byte in chunk) {
      if (byte == 10 || byte == 13) {
        sawNewline = true;
        _atLineStart = true;
        _lineIsComment = false;
        _lineIsDataPayload = false;
        continue;
      }
      if (_atLineStart) {
        if (byte == 32 || byte == 9) continue;
        _atLineStart = false;
        if (byte == 58) {
          _lineIsComment = true;
        } else {
          _lineIsDataPayload = true;
        }
      }
    }
    // Only extend the progress deadline while receiving an incomplete non-comment
    // data frame (e.g., a large JSON SSE line split across slow TCP packets).
    // Complete lines (heartbeats, blank lines, empty deltas) are judged solely
    // by semantic text/reasoning/tool/[DONE] callbacks.
    if (!sawNewline && _lineIsDataPayload && !_lineIsComment) {
      _partialPayloadMs = _clock.elapsedMilliseconds;
    } else if (sawNewline) {
      _partialPayloadMs = null;
    }
  }

  Stream<List<int>> watch(http.ByteStream body, {bool buffered = false}) {
    final useProgressWatchdog =
        streaming && !buffered && onProgressTimeout != null;
    if (useProgressWatchdog) {
      _armProgressWatchdog();
    }
    final source = useProgressWatchdog ? body : body.timeout(timeout);
    return modelTransportStream(
      source.map((chunk) {
        if (chunk.isNotEmpty) {
          _bytes += chunk.length;
          _lastByte = !streaming || buffered
              ? _progress()
              : _clock.elapsedMilliseconds;
          if (useProgressWatchdog) {
            _scanStreamChunkForPartialPayload(chunk);
          }
          if (_bytes == chunk.length) _emit('firstByte');
        }
        return chunk;
      }),
    );
  }

  void heartbeat() {
    if (++_heartbeats == 1) _emit('firstHeartbeat');
  }

  void text(int length, {bool meaningful = true}) {
    _textChars += length;
    if (meaningful) {
      _recordMeaningfulProgress(substantive: true);
      _lastText = _lastMeaningfulProgressMs;
    }
    if (_textChars == length) _emit('firstText');
  }

  void reasoning(int length, {bool meaningful = true}) {
    if (meaningful) {
      _recordMeaningfulProgress(substantive: false);
    }
    _reasoningChars += length;
    if (_reasoningChars == length) _emit('firstReasoning');
  }

  void tool() {
    _recordMeaningfulProgress(substantive: true);
    if (_tool) return;
    _tool = true;
    _emit('firstTool');
  }

  void doneMarker() {
    _recordMeaningfulProgress(substantive: true);
    _done = true;
    _emit('doneMarker');
  }

  void complete() => _finish('bodyComplete');

  void fail(Object error) {
    if (error is ModelTimeoutException) {
      _timeoutKind ??= error.kind;
    }
    _finish(switch (error) {
      TimeoutException() => 'timeout',
      http.RequestAbortedException() => 'cancelled',
      _ => 'failed',
    }, error: error);
  }

  void _finish(String event, {Object? error}) {
    if (_closed || !_clock.isRunning) return;
    _stallTimer?.cancel();
    _progressTimeoutTimer?.cancel();
    _emit(event, error: error);
    _closed = true;
    _clock.stop();
  }

  void _emit(String event, {Object? error}) {
    if (_closed) return;
    final elapsed = _clock.elapsedMilliseconds;
    final timeoutKind = error is ModelTimeoutException
        ? error.kind
        : _timeoutKind;
    final log = event == 'timeout' || event == 'failed' || event == 'stalled'
        ? AppLogger.warning
        : AppLogger.info;
    log(
      'ModelTransport',
      event,
      traceId: traceId,
      metadata: {
        'category': 'modelTransport',
        'operationId': _id,
        'traceId': traceId,
        'pid': pid,
        'turnId': turnId,
        'roundIndex': round,
        'streaming': streaming,
        'timeoutMs': timeout.inMilliseconds,
        'event': event,
        'phase': _status == null ? 'awaitHeaders' : 'readBody',
        'elapsedMs': elapsed,
        if (_status != null) 'status': _status,
        if (timeoutKind != null) 'timeoutKind': timeoutKind.name,
        if (error != null)
          'errorType': switch (error) {
            TimeoutException() => 'TimeoutException',
            HandshakeException() => 'HandshakeException',
            SocketException() => 'SocketException',
            HttpException() => 'HttpException',
            http.RequestAbortedException() => 'RequestAbortedException',
            http.ClientException() => 'ClientException',
            FormatException() => 'FormatException',
            _ => 'other',
          },
        if (error is SocketException && error.osError != null)
          'osErrorCode': error.osError!.errorCode,
        'bytes': _bytes,
        if (_lastByte != null) 'byteIdleMs': elapsed - _lastByte!,
        if (streaming) ...{
          'heartbeats': _heartbeats,
          'textChars': _textChars,
          'reasoningChars': _reasoningChars,
          'toolObserved': _tool,
          'doneMarker': _done,
          if (_lastText != null) 'textIdleMs': elapsed - _lastText!,
        },
      },
    );
  }
}
