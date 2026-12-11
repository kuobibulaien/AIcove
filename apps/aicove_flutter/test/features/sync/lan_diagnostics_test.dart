import 'dart:async';
import 'dart:io';

import 'package:aicove_flutter/src/core/app_logger.dart';
import 'package:aicove_flutter/src/core/storage/device_credential_storage.dart';
import 'package:aicove_flutter/src/features/sync/data/lan_crypto.dart';
import 'package:aicove_flutter/src/features/sync/data/lan_diagnostics.dart';
import 'package:aicove_flutter/src/features/sync/data/lan_transport.dart';
import 'package:aicove_flutter/src/features/sync/domain/lan_contract.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryCredentials extends DeviceCredentialStorage {
  final values = <String, String>{};
  @override
  Future<String?> read({required String key}) async => values[key];
  @override
  Future<void> write({required String key, required String value}) async {
    values[key] = value;
  }
}

Future<int> _unusedLoopbackPort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  await s.close();
  return port;
}

void main() {
  setUp(() {
    AppLogger.clear();
  });

  test('classifies socket errors, virtual interfaces, and proxy envs safely', () {
    expect(
      describeLanSocketError(
        const SocketException('Connection refused', osError: OSError('Connection refused', 61)),
        stage: 'connect',
      ),
      contains('连接被立即拒绝'),
    );
    expect(
      describeLanSocketError(
        const SocketException('No route to host', osError: OSError('No route to host', 65)),
        stage: 'connect',
      ),
      contains('系统无路由或本地网络权限被拦截'),
    );
    expect(
      describeLanSocketError(
        TimeoutException('timed out'),
        stage: 'wait_response',
      ),
      contains('等待对端响应超时'),
    );
    expect(isSuspectedVirtualOrProxyInterface('utun4', '192.168.50.2'), isTrue);
    expect(isSuspectedVirtualOrProxyInterface('en0', '198.18.0.1'), isTrue);
    expect(isSuspectedVirtualOrProxyInterface('en0', '100.64.1.2'), isTrue);
    expect(isSuspectedVirtualOrProxyInterface('en0', '192.168.1.20'), isFalse);

    final proxies = summarizeProxyEnvironment({
      'HTTP_PROXY': 'http://user:super-secret-pass@127.0.0.1:7890',
      'all_proxy': 'socks5://127.0.0.1:7891',
    });
    expect(proxies.join(' '), contains('HTTP_PROXY=http'));
    expect(proxies.join(' '), contains('ALL_PROXY=socks5'));
    expect(proxies.join(' '), isNot(contains('super-secret-pass')));
    expect(proxies.join(' '), isNot(contains('7890')));
  });

  test(
    'records outbound unreachable reason in diagnostics and AppLogger without hiding real cause',
    () async {
      final store = LanPeerStore(_MemoryCredentials(), loopback: true);
      final key = await LanCrypto.randomKey();
      final deadPort = await _unusedLoopbackPort();
      final diagnostics = LanDiagnosticLogBuffer();
      final transport = LanTransport(
        'dev-a',
        store,
        (_, _) async => {'ok': true},
        () {},
        loopback: true,
        preferredPort: 0,
        diagnostics: diagnostics,
      );
      await transport.start();
      addTearDown(transport.stop);

      final peer = LanPeer(
        id: 'dev-b',
        name: '手机B',
        key: key,
        approved: true,
        endpoints: [LanEndpoint('127.0.0.1', deadPort)],
      );
      store.peers['dev-b'] = peer;

      await expectLater(
        transport.rpc(peer, {'method': 'status'}),
        throwsA(
          isA<LanSyncFailure>().having(
            (e) => e.message,
            'message',
            contains('设备暂不可达'),
          ),
        ),
      );

      final outboundEvents = diagnostics.events
          .where((e) => e.category == 'outbound')
          .toList();
      expect(outboundEvents, isNotEmpty);
      expect(
        outboundEvents.map((e) => e.message).join('\n'),
        contains('连接被立即拒绝'),
      );
      expect(outboundEvents.map((e) => e.message).join('\n'), isNot(contains(key)));

      final connectLog = AppLogger.entries.value.singleWhere(
        (e) => e.source == 'LanSync' && e.metadata?['event'] == 'lanConnect',
      );
      expect(connectLog.metadata?['result'], 'failed');
      expect(connectLog.metadata?['category'], 'sync');
    },
  );

  test('records inbound 403 rejection reasons for unpaired peer and closed hello', () async {
    final storeA = LanPeerStore(_MemoryCredentials(), loopback: true);
    final storeB = LanPeerStore(_MemoryCredentials(), loopback: true);
    final diagB = LanDiagnosticLogBuffer();
    final a = LanTransport(
      'dev-a',
      storeA,
      (_, _) async => {'ok': true},
      () {},
      loopback: true,
      preferredPort: 0,
    );
    final b = LanTransport(
      'dev-b',
      storeB,
      (_, _) async => {'ok': true},
      () {},
      loopback: true,
      preferredPort: 0,
      diagnostics: diagB,
    );
    await a.start();
    await b.start();
    addTearDown(a.stop);
    addTearDown(b.stop);

    final sharedKey = await LanCrypto.randomKey();
    final peerBOnA = LanPeer(
      id: 'dev-b',
      name: 'B',
      key: sharedKey,
      approved: true,
      endpoints: [LanEndpoint('127.0.0.1', b.port)],
    );
    storeA.peers['dev-b'] = peerBOnA;

    await expectLater(
      a.rpc(peerBOnA, {'method': 'status'}),
      throwsA(isA<LanSyncFailure>()),
    );

    final http = HttpClient();
    addTearDown(() => http.close(force: true));
    final req = await http.getUrl(LanEndpoint('127.0.0.1', b.port).uri('hello'));
    final res = await req.close();
    await res.drain<void>();
    expect(res.statusCode, HttpStatus.forbidden);

    final inboundText = diagB.events
        .where((e) => e.category == 'inbound')
        .map((e) => e.message)
        .join('\n');
    expect(inboundText, contains('本机未保存设备 dev-a 的配对记录'));
    expect(inboundText, contains('未开启 6 位数字配对码'));
  });

  test(
    'diagnostic report aligns both devices for comparison and redacts secrets',
    () async {
      final pairKey = await LanCrypto.randomKey();
      final inviteKey = await LanCrypto.randomKey();
      final invite = LanInvitation(
        'mac-1',
        '我的Mac',
        inviteKey,
        DateTime(2026, 12, 11, 23, 10),
        [const LanEndpoint('192.168.31.10', 47231)],
        pin: '654321',
        pinKey: await LanCrypto.randomKey(),
      );
      final buffer = LanDiagnosticLogBuffer()
        ..record('listen', '本地 HTTP 监听已启动，实际端口 47231');

      final reportA = await buildLanConnectionDiagnosticReport(
        deviceId: 'mac-1',
        deviceName: '我的Mac',
        enabled: true,
        foreground: true,
        listening: true,
        port: 47231,
        preferredPort: 47231,
        loopback: false,
        invitation: invite,
        peers: [
          LanPeer(
            id: 'phone-1',
            name: '一加手机',
            key: pairKey,
            approved: true,
            incoming: true,
            endpoints: const [LanEndpoint('192.168.50.88', 47231)],
          )..error = '设备暂不可达，请保持两端应用打开并连接同一 Wi-Fi 或热点',
        ],
        discoveryRunning: false,
        discoveryLastError: 'mDNS blocked',
        nearby: const {},
        events: buffer.events,
        now: DateTime(2026, 12, 11, 23, 0),
        operatingSystem: 'macos',
        environment: const {'ALL_PROXY': 'socks5://secret-user:pw-999@127.0.0.1:7890'},
        interfaceEnumerator: () async => const [
          LanInterfaceAddressSnapshot(
            interfaceName: 'en0',
            address: '192.168.31.10',
            isIpv4: true,
          ),
          LanInterfaceAddressSnapshot(
            interfaceName: 'utun4',
            address: '198.18.0.1',
            isIpv4: true,
          ),
        ],
        tcpProbe: (endpoint, _) async => endpoint.host == '192.168.31.10'
            ? const LanTcpProbeResult(ok: true, elapsedMs: 2, detail: 'TCP 可连通（2 ms）')
            : const LanTcpProbeResult(
                ok: false,
                elapsedMs: 1200,
                detail: '建立连接超时 [TimeoutException]',
              ),
      );

      final reportB = await buildLanConnectionDiagnosticReport(
        deviceId: 'phone-1',
        deviceName: '一加手机',
        enabled: true,
        foreground: true,
        listening: true,
        port: 47231,
        preferredPort: 47231,
        loopback: false,
        invitation: null,
        peers: [
          LanPeer(
            id: 'mac-1',
            name: '我的Mac',
            key: pairKey,
            approved: true,
            incoming: false,
            endpoints: const [LanEndpoint('192.168.31.10', 47231)],
          ),
        ],
        discoveryRunning: true,
        discoveryLastError: null,
        nearby: const {},
        events: const [],
        now: DateTime(2026, 12, 11, 23, 0),
        operatingSystem: 'android',
        environment: const {},
        interfaceEnumerator: () async => const [
          LanInterfaceAddressSnapshot(
            interfaceName: 'wlan0',
            address: '192.168.50.88',
            isIpv4: true,
          ),
        ],
        tcpProbe: (_, _) async =>
            const LanTcpProbeResult(ok: true, elapsedMs: 3, detail: 'TCP 可连通（3 ms）'),
      );

      for (final section in [
        '【一、快速自检提示（先看这里）】',
        '【二、本机基本状态（两端比对：时间、开关、监听端口）】',
        '【三、本机网卡与地址清单（两端比对：是否在同一网段）】',
        '【四、局域网自动发现与附近设备（两端比对：广播能否互相听见）】',
        '【五、已配对／待确认设备与实时连通快测（两端比对：密钥指纹与保存地址）】',
        '【六、最近局域网连接与收发流水（最近',
      ]) {
        expect(reportA, contains(section));
        expect(reportB, contains(section));
      }

      final fp = lanKeyFingerprint(pairKey);
      expect(reportA, contains('密钥指纹: $fp'));
      expect(reportB, contains('密钥指纹: $fp'));
      expect(reportA, contains('192.168.50.88:47231 (与本机不同网段(192.168.50.x ≠ 192.168.31))'));
      expect(reportA, contains('疑似虚拟网卡/代理隧道'));
      expect(reportA, contains('ALL_PROXY=socks5'));

      // Never expose secrets, keys, PINs, or proxy credentials.
      for (final secret in [pairKey, inviteKey, invite.pinKey!, '654321', 'secret-user', 'pw-999']) {
        expect(reportA, isNot(contains(secret)));
        expect(reportB, isNot(contains(secret)));
      }
    },
  );
}
