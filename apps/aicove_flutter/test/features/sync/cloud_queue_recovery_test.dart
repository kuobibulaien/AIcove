import 'dart:convert';
import 'dart:io';

import 'package:aicove_flutter/src/features/account/domain/account_port.dart';
import 'package:aicove_flutter/src/features/sync/data/cloud_api.dart';
import 'package:aicove_flutter/src/features/sync/data/cloud_document.dart';
import 'package:aicove_flutter/src/features/sync/data/cloud_sync_engine.dart';
import 'package:aicove_flutter/src/features/sync/models/user_model.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';

import 'lan_repository_test.dart' show LanTestDevice, lanTestDevice, seedLan;

/// Exercise Dio's HTTP error conversion as well as durable SQLite state.
class _Server {
  late final HttpServer http;
  final batches = <List<Map<String, dynamic>>>[];
  final changes = <Map<String, dynamic>>[];
  final blobs = <String, List<int>>{};
  final events = <String>[];
  int? failure;
  String? rejectId;
  bool corruptDownload = false;
  Object? detail;

  Future<void> start() async {
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen((request) async {
      final response = request.response;
      response.headers.contentType = ContentType.json;
      final path = request.uri.pathSegments.last;
      if (request.uri.path.contains('/blobs/')) {
        events.add('${request.method}:$path');
        if (request.method == 'PUT') {
          blobs[path] = await request.fold<List<int>>(
            [],
            (a, b) => a..addAll(b),
          );
          response.write('{}');
        } else {
          response.headers.contentType = ContentType.binary;
          response.add(corruptDownload ? [99] : blobs[path]!);
        }
      } else if (path == 'status') {
        response.write(
          jsonEncode({
            'epoch': 'fixture',
            'cursor': changes.length,
            'media_version': 1,
            'message_snapshot_version': 1,
            'media_usage_version': 1,
            'setting_times_version': 1,
          }),
        );
      } else if (path == 'pull' || path == 'bootstrap') {
        final after = int.parse(request.uri.queryParameters['after']!);
        response.write(
          jsonEncode({
            'through': changes.length,
            'next_cursor': changes.length,
            'has_more': false,
            path == 'pull' ? 'changes' : 'entities': changes
                .skip(after)
                .toList(),
          }),
        );
      } else {
        expect(path, 'push');
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        final batch = (body['mutations'] as List).cast<Map<String, dynamic>>();
        batches.add(batch);
        if (failure != null && (rejectId == null || batch.any(_bad))) {
          response.statusCode = failure!;
          response.write(jsonEncode({'detail': detail ?? 'invalid'}));
        } else {
          final results = <Map<String, dynamic>>[];
          for (final m in batch) {
            if (_bad(m)) {
              results.add({
                'op_id': m['op_id'],
                'status': 'rejected',
                'code': 'document_too_large',
                'message': 'document too large',
              });
              continue;
            }
            events.add('push:${m['kind']}');
            final doc = {
              ...m,
              'version': (m['base_version'] as int) + 1,
              'seq': changes.length + 1,
              'deleted': m['action'] == 'delete',
            };
            changes.add(doc);
            results.add({
              'op_id': m['op_id'],
              'status': 'applied',
              'document': doc,
            });
          }
          response.write(jsonEncode({'results': results}));
        }
      }
      await response.close();
    });
  }

  bool _bad(Map m) => m['entity_id'] == rejectId;

  CloudApi api() => CloudApi(
    AccountConnection(
      server: 'http://127.0.0.1:${http.port}',
      user: UserModel(id: 1, username: 'fixture', uniqueId: 'u'),
      token: 'fixture',
    ),
  );
}

void main() {
  late Directory root;
  late LanTestDevice a, b;
  late _Server server;
  late CloudSyncEngine sender, receiver;
  final progress = <CloudProgress>[];
  late File preset;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    root = await Directory.systemTemp.createTemp('sync-queue-');
    a = await lanTestDevice(root, 'source');
    b = await lanTestDevice(root, 'other');
    server = _Server();
    await server.start();
    progress.clear();
    sender = CloudSyncEngine(
      a.local,
      server.api(),
      a.media,
      'fixture',
      onProgress: progress.add,
    );
    receiver = CloudSyncEngine(b.local, server.api(), b.media, 'fixture');
    await seedLan(a);
    preset = File('${a.local.fileRoots['presets']!.path}/p.json');
    await preset.parent.create(recursive: true);
    await preset.writeAsString('{"prompt":"bad"}');
  });

  tearDown(() async {
    for (final engine in [sender, receiver]) {
      await engine.waitForMedia();
      engine.close();
      await engine.media.close();
      await engine.local.db.close();
    }
    await server.http.close(force: true);
    await root.delete(recursive: true);
  });

  final id = cloudObjectId('presets:p.json');
  for (final http in [null, 413, 422]) {
    test(
      'mixed batch: ${http ?? "rejected"} isolates one edit until its file changes',
      () async {
        server.rejectId = id;
        server.failure = http;
        if (http == 422) {
          server.detail = [
            {
              'loc': ['body', 'mutations', 0, 'payload'],
              'msg': 'bad',
            },
          ];
        }
        await sender.enable();
        await sender.waitForMedia();
        expect(server.batches.first.length, greaterThan(1));
        expect(server.batches.length, http == null ? 1 : greaterThan(1));
        expect(
          server.changes.map((e) => e['kind']),
          containsAll(['messages', 'conversations']),
        );
        expect(await a.local.rows('SELECT * FROM cloud_dirty'), isEmpty);
        expect(await a.local.rows('SELECT * FROM cloud_outbox'), isEmpty);
        final q = (await a.local.rows('SELECT * FROM cloud_quarantine')).single;
        expect(q['entity_id'], id);
        expect(
          q['op_id'],
          server.batches.first.singleWhere(server._bad)['op_id'],
        );
        expect(q['code'], http == null ? 'document_too_large' : 'http_$http');
        expect(progress.last.message, contains('1 项'));
        expect(progress.last.quarantined, 1);
        final count = server.batches.length;
        await sender.synchronize();
        expect(server.batches, hasLength(count));
        await preset.writeAsString('{}');
        server.rejectId = null;
        server.failure = null;
        await sender.synchronize(pollOnly: true);
        expect(await a.local.rows('SELECT * FROM cloud_quarantine'), isEmpty);
        expect(server.batches.last.single['op_id'], isNot(q['op_id']));
        expect(server.changes.last['payload']['json_value'], '{}');
      },
    );
  }

  test(
    'explicit retry creates a fresh operation without changing the file',
    () async {
      server.rejectId = id;
      await sender.enable();
      final q = (await a.local.quarantined()).single;
      expect(q['message'], 'document too large');
      expect(q['quarantined_at_ms'], isPositive);
      await a.local.retryQuarantined('plugin_presets', id);
      server.rejectId = null;
      await sender.synchronize();
      expect(await a.local.quarantined(), isEmpty);
      expect(server.batches.last.single['op_id'], isNot(q['op_id']));
      expect(server.changes.last['payload']['json_value'], '{"prompt":"bad"}');
    },
  );

  test(
    '503 retains op ids; only edited snapshots are replaced before replay',
    () async {
      server.failure = 503;
      await expectLater(sender.enable(), throwsA(isA<CloudSyncFailure>()));
      await expectLater(sender.synchronize(), throwsA(isA<CloudSyncFailure>()));
      expect(server.batches.last, server.batches.first);
      await preset.writeAsString('{"prompt":"fixed"}');
      await a.local.execute(
        "UPDATE messages SET content='fixed' WHERE id='message'",
      );
      server.failure = null;
      await sender.synchronize();
      for (final old in server.batches.first) {
        final sent = server.changes.singleWhere(
          (e) => e['kind'] == old['kind'],
        );
        expect(
          sent['op_id'],
          old['kind'] == 'conversations' ? old['op_id'] : isNot(old['op_id']),
        );
      }
      expect(
        server.changes.singleWhere(
          (d) => d['kind'] == 'plugin_presets',
        )['payload']['json_value'],
        '{"prompt":"fixed"}',
      );
      expect(
        server.changes.singleWhere(
          (d) => d['kind'] == 'messages',
        )['payload']['row']['content'],
        'fixed',
      );
    },
  );

  for (final detail in [
    {'code': 'epoch_mismatch'},
    [
      {
        'loc': ['body', 'device_id'],
        'msg': 'invalid',
      },
    ],
  ]) {
    test('global 422 leaves the entire outbox retryable: $detail', () async {
      server.failure = 422;
      server.detail = detail;
      await expectLater(sender.enable(), throwsA(isA<CloudSyncFailure>()));
      expect(server.batches, hasLength(1));
      expect(await a.local.rows('SELECT * FROM cloud_outbox'), hasLength(3));
      server.failure = null;
      await sender.synchronize();
      expect(server.batches.last, server.batches.first);
    });
  }

  test(
    'large preset: upload before publication; corrupt download defers only the preset',
    () async {
      final body = '{ "prompt": "${'ab汉' * 1100000}" }\n';
      await preset.writeAsString(body);
      await sender.enable();
      await sender.waitForMedia();
      final doc = server.changes.singleWhere(
        (e) => e['kind'] == 'plugin_presets',
      );
      final digest = doc['payload']['json_value_sha256'] as String;
      expect(
        server.events,
        containsAllInOrder([
          'PUT:$digest',
          'push:media_assets',
          'push:plugin_presets',
        ]),
      );
      expect(utf8.decode(server.blobs[digest]!), body);
      expect(utf8.encode(jsonEncode(doc)).length, lessThan(4096));
      final copy = File('${b.local.fileRoots['presets']!.path}/p.json');
      server.corruptDownload = true;
      await receiver.enable();
      await receiver.waitForMedia();
      expect(await copy.exists(), isFalse);
      expect(server.events.where((e) => e == 'GET:$digest'), hasLength(1));
      expect(await b.local.read('messages', 'message'), isNotNull);
      expect(
        (await b.local.rows('SELECT kind FROM cloud_inbox')).single['kind'],
        'plugin_presets',
      );
      server.corruptDownload = false;
      await receiver.synchronize();
      expect(await copy.readAsString(), body);
      expect(await b.local.rows('SELECT * FROM cloud_inbox'), isEmpty);
      expect(await b.local.rows('SELECT * FROM cloud_dirty'), isEmpty);
      expect(server.events, contains('GET:$digest'));
      await receiver.synchronize();
      expect(
        server.changes.where((d) => d['kind'] == 'plugin_presets'),
        hasLength(1),
      );
      // A later update with a forged descriptor must not replace a known
      // good file, nor prevent unrelated messages from being applied.
      server.changes.add({
        ...doc,
        'version': 2,
        'seq': server.changes.length + 1,
        'payload': {...doc['payload'] as Map, 'json_value_sha256': '0' * 64},
      });
      final message = server.changes.firstWhere((d) => d['kind'] == 'messages');
      final original = message['payload'] as Map;
      server.changes.add({
        ...message,
        'version': 2,
        'seq': server.changes.length + 1,
        'payload': {
          ...original,
          'row': {...original['row'] as Map, 'content': 'changed'},
        },
      });
      await receiver.synchronize();
      expect(await copy.readAsString(), body);
      expect(
        (await b.local.rows('SELECT kind FROM cloud_inbox')).single['kind'],
        'plugin_presets',
      );
      expect(
        (await b.local.read('messages', 'message'))!.payload['row']['content'],
        'changed',
      );
    },
  );
}
