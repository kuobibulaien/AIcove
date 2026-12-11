import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'lan_transport.dart';

class LanDiagnosticEvent {
  const LanDiagnosticEvent({
    required this.time,
    required this.category,
    required this.message,
  });

  final DateTime time;
  final String category;
  final String message;

  String formatLine() {
    final local = time.toLocal();
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    final ss = local.second.toString().padLeft(2, '0');
    final ms = local.millisecond.toString().padLeft(3, '0');
    return '[$hh:$mm:$ss.$ms][$category] $message';
  }
}

class LanDiagnosticLogBuffer {
  LanDiagnosticLogBuffer({this.capacity = 80});

  final int capacity;
  final _events = ListQueue<LanDiagnosticEvent>();

  void record(String category, String message, {DateTime? now}) {
    if (capacity < 1) return;
    while (_events.length >= capacity) {
      _events.removeFirst();
    }
    _events.addLast(
      LanDiagnosticEvent(
        time: now ?? DateTime.now(),
        category: category,
        message: message,
      ),
    );
  }

  List<LanDiagnosticEvent> get events => List.unmodifiable(_events);
}

class LanInterfaceAddressSnapshot {
  const LanInterfaceAddressSnapshot({
    required this.interfaceName,
    required this.address,
    required this.isIpv4,
  });

  final String interfaceName;
  final String address;
  final bool isIpv4;
}

class LanTcpProbeResult {
  const LanTcpProbeResult({
    required this.ok,
    required this.elapsedMs,
    required this.detail,
  });

  final bool ok;
  final int elapsedMs;
  final String detail;
}

typedef LanInterfaceEnumerator =
    Future<List<LanInterfaceAddressSnapshot>> Function();
typedef LanTcpProbe =
    Future<LanTcpProbeResult> Function(LanEndpoint endpoint, Duration timeout);

/// Returns an irreversible 8-hex fingerprint so two devices can compare
/// derived pair keys without exposing key material.
String lanKeyFingerprint(String encodedKey) => sha256
    .convert(utf8.encode('aicove-lan-key-fp:v1:$encodedKey'))
    .toString()
    .substring(0, 8);

String? ipv4Subnet24(String host) {
  final ip = InternetAddress.tryParse(host);
  if (ip == null || ip.type != InternetAddressType.IPv4) return null;
  final b = ip.rawAddress;
  return '${b[0]}.${b[1]}.${b[2]}';
}

bool _isCgnatIpv4(InternetAddress ip) {
  final b = ip.rawAddress;
  return b[0] == 100 && b[1] >= 64 && b[1] <= 127;
}

bool _isFakeIpBenchmarkRange(InternetAddress ip) {
  final b = ip.rawAddress;
  return b[0] == 198 && (b[1] == 18 || b[1] == 19);
}

bool isSuspectedVirtualOrProxyInterface(String interfaceName, String address) {
  final lower = interfaceName.toLowerCase();
  const tokens = [
    'tun',
    'utun',
    'tap',
    'ppp',
    'wg',
    'wireguard',
    'tailscale',
    'zerotier',
    'clash',
    'mihomo',
    'sing',
    'surge',
    'shadowrocket',
    'vethernet',
    'wsl',
    'docker',
    'br-',
    'veth',
    'vmnet',
    'vmware',
    'vbox',
    'virtual',
    'hyper-v',
    'loopback',
  ];
  if (tokens.any(lower.contains)) return true;
  final ip = InternetAddress.tryParse(address);
  if (ip != null && ip.type == InternetAddressType.IPv4) {
    if (_isFakeIpBenchmarkRange(ip) || _isCgnatIpv4(ip)) return true;
  }
  return false;
}

String describeLanSocketError(Object error, {String? stage}) {
  if (error is TimeoutException) {
    return switch (stage) {
      'connect' =>
        '建立连接超时（可能被电脑防火墙、路由器/热点隔离、全局代理劫持，或对方已换新地址）[TimeoutException]',
      'wait_response' => '已连上但等待对端响应超时 [TimeoutException]',
      'read_stream' => '已连上但读取数据流中途超时 [TimeoutException]',
      _ => '网络等待超时（${stage ?? 'unknown'}）[TimeoutException]',
    };
  }
  if (error is SocketException) {
    final code = error.osError?.errorCode;
    final lower = '${error.message} ${error.osError?.message ?? ''}'
        .toLowerCase();
    final suffix = '[SocketException${code != null ? ' errno=$code' : ''}]';
    if (lower.contains('refused') || code == 61 || code == 111 || code == 10061) {
      return '连接被立即拒绝（网络可达，但对方应用未停留在前台或监听端口已变）$suffix';
    }
    if (lower.contains('operation not permitted') ||
        lower.contains('permission denied') ||
        lower.contains('no route to host') ||
        lower.contains('network is unreachable') ||
        lower.contains('host is unreachable') ||
        code == 1 ||
        code == 13 ||
        code == 51 ||
        code == 65 ||
        code == 101 ||
        code == 113 ||
        code == 10051 ||
        code == 10065) {
      return '系统无路由或本地网络权限被拦截 $suffix';
    }
    if (lower.contains('timed out') ||
        code == 60 ||
        code == 110 ||
        code == 10060) {
      return '建立连接超时（可能被电脑防火墙、路由器/热点隔离、全局代理劫持，或对方已换新地址）$suffix';
    }
    return '底层连接失败（${stage ?? 'socket'}）$suffix';
  }
  return '网络异常（${stage ?? 'unknown'}）[${error.runtimeType}]';
}

Future<List<LanInterfaceAddressSnapshot>> defaultLanInterfaceEnumerator() async {
  final list = await NetworkInterface.list(
    includeLoopback: false,
    includeLinkLocal: true,
  );
  return [
    for (final nic in list)
      for (final addr in nic.addresses)
        LanInterfaceAddressSnapshot(
          interfaceName: nic.name,
          address: addr.address,
          isIpv4: addr.type == InternetAddressType.IPv4,
        ),
  ];
}

Future<LanTcpProbeResult> defaultLanTcpProbe(
  LanEndpoint endpoint,
  Duration timeout,
) async {
  final watch = Stopwatch()..start();
  Socket? socket;
  try {
    socket = await Socket.connect(
      endpoint.host,
      endpoint.port,
      timeout: timeout,
    );
    watch.stop();
    socket.destroy();
    return LanTcpProbeResult(
      ok: true,
      elapsedMs: watch.elapsedMilliseconds,
      detail: 'TCP 可连通（${watch.elapsedMilliseconds} ms）',
    );
  } catch (e) {
    watch.stop();
    socket?.destroy();
    return LanTcpProbeResult(
      ok: false,
      elapsedMs: watch.elapsedMilliseconds,
      detail: describeLanSocketError(e, stage: 'connect'),
    );
  }
}

List<String> summarizeProxyEnvironment(Map<String, String> environment) {
  const watched = ['HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY'];
  final result = <String>[];
  for (final key in watched) {
    String? foundValue;
    for (final entry in environment.entries) {
      if (entry.key.toUpperCase() == key && entry.value.trim().isNotEmpty) {
        foundValue = entry.value.trim();
        break;
      }
    }
    if (foundValue == null) continue;
    if (key == 'NO_PROXY') {
      result.add('$key=已设置');
      continue;
    }
    final parsed = Uri.tryParse(foundValue);
    final scheme = parsed != null && parsed.scheme.isNotEmpty
        ? parsed.scheme.toLowerCase()
        : null;
    result.add(scheme != null ? '$key=$scheme（已设置）' : '$key=已设置');
  }
  return result;
}

String _formatLocalAndUtcOffset(DateTime time) {
  final local = time.toLocal();
  final utc = time.toUtc();
  final offset = local.timeZoneOffset;
  final sign = offset.isNegative ? '-' : '+';
  final abs = offset.abs();
  final oh = abs.inHours.toString().padLeft(2, '0');
  final om = (abs.inMinutes % 60).toString().padLeft(2, '0');
  return '${local.toIso8601String()} (UTC: ${utc.toIso8601String()}, 时区 UTC$sign$oh:$om)';
}

String _classifyInterfaceAddress(
  LanInterfaceAddressSnapshot entry,
  Set<String> selectedCandidates, {
  required bool loopback,
}) {
  if (!entry.isIpv4) {
    return 'IPv6 地址（当前局域网直连仅使用 IPv4）';
  }
  if (selectedCandidates.contains(entry.address)) {
    return entry.address.startsWith('169.254.')
        ? '已选入候选 [链路本地地址 169.254.x.x]'
        : '已选入局域网广播候选';
  }
  if (lanAddress(entry.address, loopback: loopback)) {
    return '合法私网地址但超出 8 个候选上限被截断';
  }
  final ip = InternetAddress.tryParse(entry.address);
  if (ip != null && ip.type == InternetAddressType.IPv4) {
    if (_isCgnatIpv4(ip)) {
      return '异地组网/运营商级私网 (100.64-127.x.x，当前直连白名单未放行)';
    }
    if (_isFakeIpBenchmarkRange(ip)) {
      return '代理 Fake-IP 段 (198.18-19.x.x)';
    }
  }
  return '公网或非传统私网 IPv4（未选入直连候选）';
}

Future<String> buildLanConnectionDiagnosticReport({
  required String deviceId,
  required String deviceName,
  required bool enabled,
  required bool foreground,
  required bool listening,
  required int port,
  required int preferredPort,
  required bool loopback,
  required LanInvitation? invitation,
  required List<LanPeer> peers,
  required bool discoveryRunning,
  required String? discoveryLastError,
  required Map<String, List<LanEndpoint>> nearby,
  required List<LanDiagnosticEvent> events,
  String? serviceError,
  String? serviceNotice,
  DateTime? now,
  String? operatingSystem,
  Map<String, String>? environment,
  LanInterfaceEnumerator? interfaceEnumerator,
  LanTcpProbe? tcpProbe,
  Duration probeTimeout = const Duration(milliseconds: 1200),
}) async {
  final current = now ?? DateTime.now();
  final osName = operatingSystem ?? Platform.operatingSystem;
  final env = environment ?? Platform.environment;
  final enumerate = interfaceEnumerator ?? defaultLanInterfaceEnumerator;
  final probe = tcpProbe ?? defaultLanTcpProbe;

  List<LanInterfaceAddressSnapshot> interfaces;
  String? interfaceError;
  try {
    interfaces = await enumerate();
  } catch (e) {
    interfaces = const [];
    interfaceError = e.toString();
  }

  final rawCandidates = loopback
      ? (listening && port > 0 ? [LanEndpoint('127.0.0.1', port)] : <LanEndpoint>[])
      : prioritizeLanEndpoints([
          for (final item in interfaces)
            if (item.isIpv4 && lanAddress(item.address))
              LanEndpoint(item.address, port > 0 ? port : preferredPort),
        ]).take(8).toList();
  final selectedCandidateHosts = rawCandidates.map((e) => e.host).toSet();
  final localSubnets = {
    for (final item in rawCandidates)
      if (ipv4Subnet24(item.host) != null && !item.host.startsWith('169.254.'))
        ipv4Subnet24(item.host)!,
  };

  final probeFutures = <String, Future<LanTcpProbeResult>>{};
  LanTcpProbeResult? selfProbeResult;
  if (listening && port > 0 && rawCandidates.isNotEmpty) {
    final selfTarget = LanEndpoint(rawCandidates.first.host, port);
    probeFutures['self'] = probe(selfTarget, probeTimeout);
  }
  for (final peer in peers) {
    for (final ep in peer.endpoints) {
      final key = '${peer.id}|${ep.host}:${ep.port}';
      probeFutures.putIfAbsent(key, () => probe(ep, probeTimeout));
    }
  }
  final probeResults = <String, LanTcpProbeResult>{};
  await Future.wait([
    for (final entry in probeFutures.entries)
      entry.value.then((value) => probeResults[entry.key] = value),
  ]);
  selfProbeResult = probeResults['self'];

  final proxySummary = summarizeProxyEnvironment(env);
  final suspectedVirtualCount = interfaces
      .where(
        (item) =>
            item.isIpv4 &&
            isSuspectedVirtualOrProxyInterface(item.interfaceName, item.address),
      )
      .length;
  final nonLinkLocalIpv4Candidates = rawCandidates
      .where((e) => !e.host.startsWith('169.254.'))
      .toList();

  // Compute automated self-check hints.
  final hints = <String>[];
  if (!enabled) hints.add('局域网同步总开关未开启。');
  if (!foreground) hints.add('应用当前处于后台状态，监听与主动连接已按策略暂停。');
  if (enabled && foreground && (!listening || port <= 0)) {
    hints.add('本地 HTTP 监听服务未运行（端口无效）。');
  } else if (listening && preferredPort > 0 && port != preferredPort) {
    hints.add(
      '默认端口 $preferredPort 被占用，已改用临时端口 $port（仅靠纯 6 位数字扫描可能找不到，请尽量保持自动发现畅通或改用扫码）。',
    );
  }
  if (selfProbeResult != null && !selfProbeResult.ok) {
    hints.add(
      '本机自检端口 (${rawCandidates.first.host}:$port) 未通：${selfProbeResult.detail}',
    );
  }
  if (rawCandidates.isEmpty) {
    hints.add('未检测到任何可用的传统私网 IPv4 地址（仅支持 10.x / 172.16-31.x / 192.168.x / 169.254.x）。');
  } else if (nonLinkLocalIpv4Candidates.isEmpty) {
    hints.add('仅检测到 169.254.x.x 链路本地地址，尚未获取到路由器的正常局域网 IP。');
  }
  if (suspectedVirtualCount > 0) {
    hints.add('检测到 $suspectedVirtualCount 个疑似虚拟网卡/代理/异地组网接口，若开着全局代理请先关闭后再试。');
  }
  if (proxySummary.isNotEmpty) {
    hints.add('检测到系统代理环境变量（${proxySummary.join(', ')}），局域网直连已设为 DIRECT，但全局 TUN 代理仍可能劫持底层流量。');
  }
  if (!discoveryRunning && enabled && foreground) {
    hints.add(
      '局域网自动发现（Bonjour/mDNS）当前未运行${discoveryLastError != null ? '：$discoveryLastError' : '（常见于路由器或热点屏蔽组播）'}。',
    );
  }
  for (final peer in peers) {
    final peerSubnets = {
      for (final ep in peer.endpoints)
        if (ipv4Subnet24(ep.host) != null) ipv4Subnet24(ep.host)!,
    };
    if (localSubnets.isNotEmpty &&
        peerSubnets.isNotEmpty &&
        localSubnets.intersection(peerSubnets).isEmpty) {
      hints.add(
        '已保存对端「${peer.name}」的候选网段 (${peerSubnets.join(', ')}) 与本机网段 (${localSubnets.join(', ')}) 不一致，可能不在同一网段或对方已重连换号。',
      );
    }
    if (peer.endpoints.isNotEmpty &&
        peer.endpoints.every(
          (ep) => probeResults['${peer.id}|${ep.host}:${ep.port}']?.ok != true,
        )) {
      hints.add('对端「${peer.name}」所有候选地址当前实时 TCP 探测均不可达，请对照另一台设备的导出日志核对端口与网段。');
    }
  }

  final buf = StringBuffer();
  buf.writeln('AIcove 局域网同步连接诊断报告');
  buf.writeln('========================================');
  buf.writeln();

  buf.writeln('【一、快速自检提示（先看这里）】');
  if (hints.isEmpty) {
    buf.writeln('- 本机基础监听、私网网卡与基础状态未见明显异常；若仍连不上，请把两台设备的本报告左右并排，重点比对第 2 节时间/端口、第 3 节网段和第 5 节密钥指纹。');
  } else {
    for (final hint in hints) {
      buf.writeln('- $hint');
    }
  }
  buf.writeln();

  buf.writeln('【二、本机基本状态（两端比对：时间、开关、监听端口）】');
  buf.writeln('导出时间: ${_formatLocalAndUtcOffset(current)}');
  buf.writeln('操作系统: $osName');
  buf.writeln('本机名称: ${deviceName.isEmpty ? '（未命名）' : deviceName}');
  buf.writeln('设备编号: $deviceId');
  buf.writeln('同步总开关: ${enabled ? '已开启' : '未开启'}');
  buf.writeln('应用前后台: ${foreground ? '前台活跃' : '后台/已暂停'}');
  buf.writeln('本地监听状态: ${listening ? '正在监听' : '未监听'}');
  buf.writeln(
    '实际监听端口: ${port > 0 ? port : '无'} (期望默认端口: ${preferredPort > 0 ? preferredPort : '随机'})',
  );
  if (selfProbeResult != null) {
    buf.writeln(
      '本机端口自检 (${rawCandidates.first.host}:$port): ${selfProbeResult.detail}',
    );
  } else {
    buf.writeln('本机端口自检: 未执行（未监听或无可用候选 IP）');
  }
  if (invitation != null) {
    final remaining = invitation.expires.difference(current);
    final expired = remaining.isNegative;
    buf.writeln(
      '当前配对邀请: ${expired ? '已过期' : '有效（剩余约 ${remaining.inSeconds} 秒）'} · 6位数字输入口: ${invitation.pinOpen ? '开放中（已错 ${invitation.pinFailures} 次）' : '已关闭'}',
    );
  } else {
    buf.writeln('当前配对邀请: 未生成');
  }
  buf.writeln(
    '系统代理环境变量: ${proxySummary.isEmpty ? '未检测到' : proxySummary.join(' ; ')}',
  );
  if (serviceNotice != null && serviceNotice.isNotEmpty) {
    buf.writeln('页面提示文案: $serviceNotice');
  }
  if (serviceError != null && serviceError.isNotEmpty) {
    buf.writeln('页面当前报错: $serviceError');
  }
  buf.writeln();

  buf.writeln('【三、本机网卡与地址清单（两端比对：是否在同一网段）】');
  if (interfaceError != null) {
    buf.writeln('- 枚举本机网卡失败: $interfaceError');
  } else if (interfaces.isEmpty) {
    buf.writeln('- 未枚举到任何非回环网卡地址');
  } else {
    buf.writeln(
      '入围私网候选（共 ${rawCandidates.length} 个，最多 8 个）: ${rawCandidates.isEmpty ? '无' : rawCandidates.map((e) => '${e.host}:${e.port}').join(', ')}',
    );
    for (final item in interfaces) {
      final tag = _classifyInterfaceAddress(
        item,
        selectedCandidateHosts,
        loopback: loopback,
      );
      final virt =
          item.isIpv4 &&
              isSuspectedVirtualOrProxyInterface(item.interfaceName, item.address)
          ? ' [疑似虚拟网卡/代理隧道]'
          : '';
      buf.writeln('- ${item.interfaceName} | ${item.address} | $tag$virt');
    }
  }
  buf.writeln();

  buf.writeln('【四、局域网自动发现与附近设备（两端比对：广播能否互相听见）】');
  buf.writeln('Bonjour/mDNS 服务状态: ${discoveryRunning ? '运行中' : '未运行'}');
  if (discoveryLastError != null && discoveryLastError.isNotEmpty) {
    buf.writeln('最近自动发现异常: $discoveryLastError');
  }
  if (nearby.isEmpty) {
    buf.writeln('附近广播发现的 AIcove 设备: 无（若两端确认在同一个 Wi-Fi，说明路由器或系统屏蔽了 mDNS 组播）');
  } else {
    buf.writeln('附近广播发现的 AIcove 设备（共 ${nearby.length} 台）:');
    for (final entry in nearby.entries) {
      final eps = entry.value.map((e) => '${e.host}:${e.port}').join(', ');
      buf.writeln('- 设备 ${entry.key} -> [$eps]');
    }
  }
  buf.writeln();

  buf.writeln('【五、已配对／待确认设备与实时连通快测（两端比对：密钥指纹与保存地址）】');
  if (peers.isEmpty) {
    buf.writeln('- 本机尚未保存任何已配对或待确认设备');
  } else {
    for (final peer in peers) {
      final keyFp = lanKeyFingerprint(peer.key);
      final statusText = !peer.approved
          ? (peer.incoming ? '待本机确认' : '等待对方确认')
          : (peer.online ? '在线' : '离线/暂不可达');
      final lastSyncText = peer.lastSync != null
          ? peer.lastSync!.toLocal().toIso8601String()
          : '从未同步';
      buf.writeln(
        '- 设备「${peer.name}」(${peer.id}) | 状态: $statusText | 方向: ${peer.incoming ? '被动接受配对' : '主动发起配对'} | 密钥指纹: $keyFp | 最近同步: $lastSyncText',
      );
      if (peer.error != null && peer.error!.isNotEmpty) {
        buf.writeln('  最近报错: ${peer.error}');
      }
      if (peer.endpoints.isEmpty) {
        buf.writeln('  已保存候选地址: 无');
      } else {
        for (final ep in peer.endpoints) {
          final subnet = ipv4Subnet24(ep.host);
          final sameSubnet =
              subnet != null && localSubnets.contains(subnet)
                  ? '与本机同网段($subnet.x)'
                  : (localSubnets.isEmpty || subnet == null
                        ? '网段未知'
                        : '与本机不同网段($subnet.x ≠ ${localSubnets.join('/')})');
          final probeRes = probeResults['${peer.id}|${ep.host}:${ep.port}'];
          final probeText = probeRes == null
              ? '未探测'
              : probeRes.detail;
          buf.writeln('  - 候选 ${ep.host}:${ep.port} ($sameSubnet) -> $probeText');
        }
      }
    }
  }
  buf.writeln();

  buf.writeln('【六、最近局域网连接与收发流水（最近 ${events.length} 条）】');
  if (events.isEmpty) {
    buf.writeln('- 暂无最近连接事件');
  } else {
    for (final event in events) {
      buf.writeln('- ${event.formatLine()}');
    }
  }

  return buf.toString().trimRight();
}
