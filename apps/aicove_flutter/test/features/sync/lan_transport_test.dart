import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:aicove_flutter/src/core/storage/device_credential_storage.dart';
import 'package:aicove_flutter/src/features/sync/data/lan_crypto.dart';
import 'package:aicove_flutter/src/features/sync/data/lan_transport.dart';
import 'package:aicove_flutter/src/features/sync/domain/lan_contract.dart';

class LanMemoryCredentials extends DeviceCredentialStorage {
  final values = <String, String>{};
  @override
  Future<String?> read({required String key}) async => values[key];
  @override
  Future<void> write({required String key, required String value}) async {
    values[key] = value;
  }
}

void main() {
  test(
    'crypto binds device, request and response and rejects tampering',
    () async {
      final key = await LanCrypto.randomKey();
      final box = await LanCrypto.seal(
        key,
        {'message': '秘密'},
        from: 'a',
        to: 'b',
        requestId: 'request',
      );
      expect(
        await LanCrypto.open(
          key,
          box,
          from: 'a',
          to: 'b',
          requestId: 'request',
        ),
        {'message': '秘密'},
      );
      for (final args in [
        ('x', 'b', 'request', false),
        ('a', 'b', 'wrong', false),
        ('a', 'b', 'request', true),
      ]) {
        await expectLater(
          LanCrypto.open(
            key,
            box,
            from: args.$1,
            to: args.$2,
            requestId: args.$3,
            response: args.$4,
          ),
          throwsA(isA<LanSyncFailure>()),
        );
      }
      final changed = {
        ...box,
        'ciphertext': base64Url.encode([1, 2, 3]),
      };
      await expectLater(
        LanCrypto.open(key, changed, from: 'a', to: 'b', requestId: 'request'),
        throwsA(isA<LanSyncFailure>()),
      );
      expect(
        await LanCrypto.pairKey(key, 'a', 'b'),
        await LanCrypto.pairKey(key, 'b', 'a'),
      );
      expect(
        await LanCrypto.pairKey(key, 'a', 'c'),
        isNot(await LanCrypto.pairKey(key, 'a', 'b')),
      );
    },
  );
  test(
    'pairing requires host approval, rejects replay/revocation and survives restart',
    () async {
      final aCredentials = LanMemoryCredentials(),
          bCredentials = LanMemoryCredentials();
      final aStore = LanPeerStore(aCredentials, loopback: true),
          bStore = LanPeerStore(bCredentials, loopback: true);
      var calls = 0;
      Future<Map<String, dynamic>> handler(
        LanPeer p,
        Map<String, dynamic> body,
      ) async {
        calls++;
        return {'ok': true};
      }

      final a = LanTransport('a', aStore, handler, () {}, loopback: true);
      final b = LanTransport('b', bStore, handler, () {}, loopback: true);
      await a.start();
      await b.start();
      addTearDown(() async {
        await a.stop();
        await b.stop();
      });
      final code = await a.invite('电脑');
      await b.pair(code, '手机');
      expect(aStore.peers['b']!.approved, false);
      await expectLater(
        b.rpc(bStore.peers['a']!, {'method': 'data'}),
        throwsA(isA<LanSyncFailure>()),
      );
      expect(calls, 0);
      aStore.peers['b']!.approved = true;
      await aStore.save();
      expect(
        (await b.rpc(bStore.peers['a']!, {'method': 'status'}))['approved'],
        true,
      );
      bStore.peers['a']!.approved = true;
      expect((await b.rpc(bStore.peers['a']!, {'method': 'data'}))['ok'], true);
      final peer = bStore.peers['a']!;
      final envelope = await LanCrypto.seal(
        peer.key,
        {'method': 'data'},
        from: 'b',
        to: 'a',
        requestId: 'replay',
      );
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      Future<int> send(Map<String, dynamic> value) async {
        final req = await client.postUrl(peer.endpoints.first.uri('rpc'));
        req.write(jsonEncode(value));
        final res = await req.close();
        await res.drain<void>();
        return res.statusCode;
      }

      expect(await send(envelope), 200);
      expect(await send(envelope), 403);
      expect(await send({...envelope, 'request_id': 'forged'}), 403);
      expect(calls, 2);
      await a.stop();
      await a.start();
      final restored = LanPeerStore(aCredentials, loopback: true);
      await restored.load();
      expect(restored.peers['b']!.key, aStore.peers['b']!.key);
      peer.endpoints = await a.addresses();
      expect((await b.rpc(peer, {'method': 'data'}))['ok'], true);
      // Refresh addresses with a newly scanned invitation using the retained key.
      final retainedKey = peer.key;
      peer.endpoints = [const LanEndpoint('127.0.0.1', 1)];
      await b.pair(await a.invite('电脑'), '手机');
      expect(peer.key, retainedKey);
      expect((await b.rpc(peer, {'method': 'data'}))['ok'], true);
      aStore.peers.remove('b');
      await aStore.save();
      await expectLater(
        b.rpc(peer, {'method': 'data'}),
        throwsA(isA<LanSyncFailure>()),
      );
    },
  );
  test(
    'expired invitations and public/DNS pairing addresses are rejected',
    () async {
      final key = await LanCrypto.randomKey();
      final expired = LanInvitation(
        'a',
        '电脑',
        key,
        DateTime.now().subtract(const Duration(seconds: 1)),
        [const LanEndpoint('192.168.1.2', 80)],
      );
      expect(
        () => LanInvitation.parse(expired.code),
        throwsA(isA<LanSyncFailure>()),
      );
      for (final host in ['8.8.8.8', 'example.com', '127.0.0.1', '0.0.0.0']) {
        expect(
          () => LanEndpoint.fromJson({'host': host, 'port': 80}),
          throwsA(isA<LanSyncFailure>()),
        );
      }
      expect(lanAddress('192.168.1.2'), true);
      expect(lanAddress('172.31.2.3'), true);
      expect(lanAddress('172.32.0.1'), false);
    },
  );
  test(
    'prioritizeLanEndpoints puts private IPv4 ahead of link-local and deduplicates',
    () {
      final sorted = prioritizeLanEndpoints([
        const LanEndpoint('169.254.1.2', 47231),
        const LanEndpoint('192.168.1.5', 47231),
        const LanEndpoint('169.254.3.4', 47231),
        const LanEndpoint('192.168.1.5', 47231),
        const LanEndpoint('10.0.0.8', 47231),
      ]);
      expect(
        sorted.map((e) => e.host).toList(),
        ['192.168.1.5', '10.0.0.8', '169.254.1.2', '169.254.3.4'],
      );
    },
  );
  test(
    'endpoint fallback after timeout uses a fresh request_id and does not hit replay 403',
    () async {
      final aStore = LanPeerStore(LanMemoryCredentials(), loopback: true);
      final bStore = LanPeerStore(LanMemoryCredentials(), loopback: true);
      final a = LanTransport('a', aStore, (p, b) async => {'ok': true}, () {},
          loopback: true, preferredPort: 0);
      final b = LanTransport(
        'b',
        bStore,
        (p, b) async => {'ok': true},
        () {},
        loopback: true,
        preferredPort: 0,
        dataRpcTimeout: const Duration(milliseconds: 150),
      );
      await a.start();
      await b.start();
      addTearDown(() async {
        await a.stop();
        await b.stop();
      });
      await b.pair(await a.invite('电脑'), '手机');
      aStore.peers['b']!.approved = true;
      bStore.peers['a']!.approved = true;

      // 代理先把请求真实转发给 a（使 a 登记该 request_id 到防重放表），但延迟 300ms 返回，逼 b 超时切换备用地址。
      var slowCalls = 0;
      final slowProxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => slowProxy.close(force: true));
      slowProxy.listen((req) async {
        slowCalls++;
        final body = await utf8.decoder.bind(req).join();
        final forwardClient = HttpClient();
        try {
          final forwardReq = await forwardClient.postUrl(
            LanEndpoint('127.0.0.1', a.port).uri('rpc'),
          );
          forwardReq.headers.contentType = ContentType.json;
          forwardReq.write(body);
          final forwardRes = await forwardReq.close();
          final reply = await utf8.decoder.bind(forwardRes).join();
          await Future<void>.delayed(const Duration(milliseconds: 300));
          req.response.statusCode = forwardRes.statusCode;
          req.response.headers.contentType = ContentType.json;
          req.response.write(reply);
          await req.response.close();
        } finally {
          forwardClient.close(force: true);
        }
      });

      final peer = LanPeer.fromJson(
        bStore.peers['a']!.toJson(),
        loopback: true,
      );
      bStore.peers['a'] = peer;
      peer.endpoints = [
        LanEndpoint('127.0.0.1', slowProxy.port),
        LanEndpoint('127.0.0.1', a.port),
      ];
      final res = await b.rpc(peer, {'method': 'manifest', 'after': ''});
      expect(res['ok'], true);
      expect(slowCalls, 1);
    },
  );
  test(
    'transient HTTP 429 retries with backoff and fresh request_id until success',
    () async {
      final aStore = LanPeerStore(LanMemoryCredentials(), loopback: true);
      final bStore = LanPeerStore(LanMemoryCredentials(), loopback: true);
      final a = LanTransport('a', aStore, (p, b) async => {'ok': true}, () {},
          loopback: true, preferredPort: 0);
      final b = LanTransport('b', bStore, (p, b) async => {'ok': true}, () {},
          loopback: true, preferredPort: 0);
      await a.start();
      await b.start();
      addTearDown(() async {
        await a.stop();
        await b.stop();
      });
      await b.pair(await a.invite('电脑'), '手机');
      aStore.peers['b']!.approved = true;
      bStore.peers['a']!.approved = true;

      var attempts = 0;
      final seenRequestIds = <String>{};
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => proxy.close(force: true));
      proxy.listen((req) async {
        attempts++;
        final rawBody = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(rawBody) as Map<String, dynamic>;
        seenRequestIds.add(decoded['request_id'] as String);
        if (attempts <= 2) {
          req.response.statusCode = HttpStatus.tooManyRequests;
          req.response.headers.set(HttpHeaders.retryAfterHeader, '1');
          await req.response.close();
          return;
        }
        final forwardClient = HttpClient();
        try {
          final forwardReq = await forwardClient.postUrl(
            LanEndpoint('127.0.0.1', a.port).uri('rpc'),
          );
          forwardReq.headers.contentType = ContentType.json;
          forwardReq.write(rawBody);
          final forwardRes = await forwardReq.close();
          final reply = await utf8.decoder.bind(forwardRes).join();
          req.response.statusCode = forwardRes.statusCode;
          req.response.headers.contentType = ContentType.json;
          req.response.write(reply);
          await req.response.close();
        } finally {
          forwardClient.close(force: true);
        }
      });

      final peer = bStore.peers['a']!;
      peer.endpoints = [LanEndpoint('127.0.0.1', proxy.port)];
      final res = await b.rpc(peer, {'method': 'manifest', 'after': ''});
      expect(res['ok'], true);
      expect(attempts, 3);
      expect(seenRequestIds, hasLength(3));
    },
  );
}
