import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aicove_agent_kernel/aicove_agent_kernel.dart';
import 'package:aicove_flutter/src/core/api/agent_api.dart';
import 'package:aicove_flutter/src/core/api/request_control.dart';
import 'package:aicove_flutter/src/core/app_logger.dart';
import 'package:aicove_flutter/src/features/observability/diagnostic_bundle.dart';
import 'package:aicove_flutter/src/features/observability/trace_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

class _Client extends http.BaseClient {
  _Client(this.reply);
  final Future<http.StreamedResponse> Function() reply;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => reply();
}

Future<SendMessageRichResult> _send(
  _Client client, {
  bool stream = true,
  String model = 'openai:gpt-4o-mini',
  Duration timeout = const Duration(seconds: 120),
}) {
  final api = AgentApiClient(client: client, timeout: timeout);
  final send = stream ? api.sendMessageRichStream : api.sendMessageRich;
  return send(
    agentId: 'a',
    sessionId: 'chat',
    modelFullId: model,
    messages: const [],
    userText: 'PRIVATE',
    providerApiKey: 'SECRET',
    turnId: 'msg_1',
    traceId: 'tr_1',
    roundIndex: 2,
  );
}

List<Map> get _events => [
  for (final e in AppLogger.entries.value)
    if (e.metadata?['category'] == 'modelTransport')
      sanitizeDiagnosticEntry(e.toJson(), 'app_2026-12-15.jsonl')!['metadata']
          as Map,
];

// Advance just the diagnostic deadline, leaving HTTP timeouts and real stream
// subscriptions alone. No sleep, special production clock or test hook.
class _Deadlines {
  Timer? _timer;
  late void Function() _fire;
  bool get active => _timer?.isActive ?? false;

  void fireIfActive() {
    if (!active) return;
    _timer!.cancel();
    _fire();
  }

  Future<T> run<T>(Future<T> Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, delay, callback) {
        final timer = parent.createTimer(zone, delay, callback);
        if (delay > Duration.zero && delay <= const Duration(seconds: 30)) {
          expect(active, isFalse);
          _timer = timer;
          _fire = () => zone.run(callback);
        }
        return timer;
      },
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    AppLogger.clear();
    TraceStore.instance.debugResetForTest();
  });

  test('heartbeats cannot mask a stall; recovery does not re-arm it', () async {
    final deadlines = _Deadlines();
    final listening = Completer<void>();
    final body = StreamController<List<int>>(onListen: listening.complete);
    final pending = deadlines.run(
      () => _send(_Client(() async => http.StreamedResponse(body.stream, 200))),
    );
    await listening.future;
    for (var i = 0; i < 3; i++) {
      body.add(utf8.encode(': PRIVATE\n\n'));
      await Future<void>.delayed(Duration.zero);
      deadlines.fireIfActive();
    }
    expect(_events.map((e) => e['event']), [
      'dispatch',
      'headers',
      'firstByte',
      'firstHeartbeat',
      'stalled',
    ]);
    expect(_events.last['heartbeats'], greaterThan(0));
    expect(_events.last['textChars'], 0);
    body.add(
      utf8.encode('data: {"choices":[{"delta":{"content":"PRIVATE"}}]}\n\n'),
    );
    await Future<void>.delayed(Duration.zero);
    expect(deadlines.active, isFalse);
    body.add(utf8.encode('data: [DONE]\n\n'));
    await body.close();
    expect((await pending).text, isNotEmpty);
    expect(_events.where((e) => e['event'] == 'stalled'), hasLength(1));
    expect(_events.last['event'], 'bodyComplete');
    expect(_events.last['doneMarker'], true);
    expect(_events.last['textChars'], greaterThan(0));
    expect(_events.map((e) => e['operationId']).toSet(), hasLength(1));
    expect(
      _events.every(
        (e) =>
            e['traceId'] == 'tr_1' &&
            e['roundIndex'] == 2 &&
            e['turnId'] == 'msg_1',
      ),
      isTrue,
    );
    expect(jsonEncode(_events), isNot(contains('PRIVATE')));
    expect(jsonEncode(_events), isNot(contains('SECRET')));
  });

  test(
    'continuous output only logs milestones even for a long reply',
    () async {
      final deadlines = _Deadlines();
      final listening = Completer<void>();
      final body = StreamController<List<int>>(onListen: listening.complete);
      final pending = deadlines.run(
        () =>
            _send(_Client(() async => http.StreamedResponse(body.stream, 200))),
      );
      await listening.future;
      for (var i = 0; i < 12; i++) {
        final delta = i < 6
            ? {'reasoning_content': 'thinking'}
            : {'content': 'text$i'};
        final json = jsonEncode({
          'choices': [
            {'delta': delta},
          ],
        });
        body.add(utf8.encode('data: $json\n\n'));
        await Future<void>.delayed(Duration.zero);
        if (i % 3 == 2) deadlines.fireIfActive();
      }
      expect(deadlines.active, isTrue);
      body.add(utf8.encode('data: [DONE]\n\n'));
      await body.close();
      await pending;
      expect(deadlines.active, isFalse);
      expect(_events.map((e) => e['event']), [
        'dispatch',
        'headers',
        'firstByte',
        'firstReasoning',
        'firstText',
        'doneMarker',
        'bodyComplete',
      ]);
    },
  );

  test('tool fragments advance the deadline, pings after a tool do not', () async {
    final deadlines = _Deadlines();
    final listening = Completer<void>();
    final body = StreamController<List<int>>(onListen: listening.complete);
    final pending = deadlines.run(
      () => _send(
        _Client(() async => http.StreamedResponse(body.stream, 200)),
        model: 'claude:claude-test',
      ),
    );
    await listening.future;
    Future<void> send(String json) async {
      body.add(utf8.encode('data: $json\n\n'));
      await Future<void>.delayed(Duration.zero);
      deadlines.fireIfActive();
    }

    await send(
      '{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"t","name":"lookup"}}',
    );
    for (final part in ['{', '}']) {
      await send(
        '{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"$part"}}',
      );
    }
    expect(_events.where((e) => e['event'] == 'firstTool'), hasLength(1));
    expect(deadlines.active, isTrue);
    await send('{"type":"ping"}');
    expect(_events.last['event'], 'stalled');
    await body.close();
    expect((await pending).toolCalls.single.name, 'lookup');
  });

  test(
    'no headers gives one snapshot without cancelling the request',
    () async {
      final deadlines = _Deadlines();
      final response = Completer<http.StreamedResponse>();
      final started = Completer<void>();
      final pending = deadlines.run(
        () => _send(
          _Client(() {
            started.complete();
            return response.future;
          }),
          stream: false,
        ),
      );
      await started.future;
      expect(_events.map((e) => e['event']), ['dispatch']);
      deadlines.fireIfActive();
      expect(_events.map((e) => e['event']), ['dispatch', 'stalled']);
      expect(deadlines.active, isFalse);
      expect(_events.last['phase'], 'awaitHeaders');
      response.complete(
        http.StreamedResponse(
          Stream.value(
            utf8.encode('{"choices":[{"message":{"content":"ok"}}]}'),
          ),
          200,
        ),
      );
      expect((await pending).text, 'ok');
      expect(_events.last['event'], 'bodyComplete');
    },
  );

  test('non-stream dispatch timeout is not a body timeout', () async {
    await expectLater(
      _send(
        _Client(() => Completer<http.StreamedResponse>().future),
        stream: false,
        timeout: const Duration(milliseconds: 10),
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(_events.map((e) => e['event']), ['dispatch', 'timeout']);
    expect(_events.last['phase'], 'awaitHeaders');
    expect(_events.last['timeoutMs'], 10);
  });

  test(
    'idle body timeout survives a Release bundle without the payload',
    () async {
      final body = StreamController<List<int>>();
      addTearDown(body.close);
      body.add(utf8.encode(': PRIVATE\n\n'));
      await expectLater(
        _send(
          _Client(() async => http.StreamedResponse(body.stream, 200)),
          timeout: const Duration(milliseconds: 30),
        ),
        throwsA(isA<TimeoutException>()),
      );
      final dir = await Directory.systemTemp.createTemp('transport_bundle_');
      addTearDown(() => dir.delete(recursive: true));
      final now = DateTime.now();
      final name = 'app_${now.toIso8601String().substring(0, 10)}.jsonl';
      final entries = AppLogger.entries.value.map(
        (e) => jsonEncode(e.toJson()),
      );
      await File('${dir.path}/$name').writeAsString('${entries.join('\n')}\n');
      final bundle = utf8.decode(
        await createDiagnosticBundle(dir.path, now: now),
      );
      expect(bundle, isNot(contains('PRIVATE')));
      expect(bundle, isNot(contains('SECRET')));
      final lines = jsonDecode(bundle)['files'][name] as String;
      final events = const LineSplitter()
          .convert(lines)
          .map(jsonDecode)
          .map((e) => e['metadata'])
          .whereType<Map>();
      final last = events.lastWhere((e) => e['category'] == 'modelTransport');
      expect(last['event'], 'timeout');
      expect(last['phase'], 'readBody');
      expect(last['status'], 200);
      expect(last['heartbeats'], 1);
      expect(last['textChars'], 0);
    },
  );

  test(
    'disconnect after first packet keeps byte count and error type only',
    () async {
      Stream<List<int>> broken() async* {
        yield [58, 10];
        throw http.ClientException('PRIVATE');
      }

      await expectLater(
        _send(_Client(() async => http.StreamedResponse(broken(), 200))),
        throwsA(isA<http.ClientException>()),
      );
      expect(_events.last['event'], 'failed');
      expect(_events.last['phase'], 'readBody');
      expect(_events.last['bytes'], 2);
      expect(_events.last['errorType'], 'ClientException');
      expect(jsonEncode(_events), isNot(contains('PRIVATE')));
    },
  );

  test(
    'cancellation while waiting for headers closes the attempt once',
    () async {
      final deadlines = _Deadlines();
      final signal = KernelCancellation();
      final started = Completer<void>();
      final response = Completer<http.StreamedResponse>();
      final pending = deadlines.run(
        () => RequestControl.run(
          signal,
          () => _send(
            _Client(() {
              started.complete();
              return response.future;
            }),
          ),
        ),
      );
      await started.future;
      signal.cancel();
      await expectLater(pending, throwsA(isA<KernelCancelledException>()));
      // The caller and the transport are separate listeners on the signal.
      await signal.whenCancelled;
      expect(deadlines.active, isFalse);
      response.completeError(http.RequestAbortedException());
      await Future<void>.delayed(Duration.zero);
      expect(_events.map((e) => e['event']), ['dispatch', 'cancelled']);
    },
  );

  test(
    'HTTP compatibility retry has a new operation under the same trace',
    () async {
      AgentApiClient.clearStreamUsageFallbackCache();
      var calls = 0;
      await _send(
        _Client(
          () async => ++calls == 1
              ? http.StreamedResponse(
                  Stream.value(utf8.encode('unsupported stream_options')),
                  400,
                )
              : http.StreamedResponse(
                  Stream.value(
                    utf8.encode(
                      'data: {"choices":[{"delta":{"content":"ok"}}]}\n\ndata: [DONE]\n\n',
                    ),
                  ),
                  200,
                ),
        ),
      );
      final ends = _events.where((e) => e['event'] == 'bodyComplete');
      expect(ends.map((e) => e['status']), [400, 200]);
      expect(ends.map((e) => e['operationId']).toSet(), hasLength(2));
      expect(ends.map((e) => e['traceId']).toSet(), {'tr_1'});
    },
  );
}
