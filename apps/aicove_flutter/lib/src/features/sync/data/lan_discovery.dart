import 'dart:async';
import 'package:bonsoir/bonsoir.dart';
import 'lan_transport.dart';

abstract interface class LanDiscovery {
  bool get isRunning;
  Future<void> start(
    String deviceId,
    int port,
    void Function(String, List<LanEndpoint>) found,
  );
  Future<void> stop();
}

abstract interface class LanDiscoveryLifecycle {
  set onStopped(void Function()? callback);
}

abstract interface class LanDiscoveryDiagnostics {
  String? get lastError;
  set onDiagnostic(void Function(String message)? callback);
}

class BonjourLanDiscovery
    implements LanDiscovery, LanDiscoveryLifecycle, LanDiscoveryDiagnostics {
  // The native registration deadline is 5 seconds. Also bound the Dart wait
  // so a lost platform reply still releases the partially registered action.
  static const _startTimeout = Duration(seconds: 6);
  BonsoirBroadcast? _broadcast;
  BonsoirDiscovery? _discovery;
  StreamSubscription<BonsoirDiscoveryEvent>? _events;
  StreamSubscription<BonsoirBroadcastEvent>? _broadcastEvents;
  bool _running = false;
  @override
  void Function()? onStopped;
  @override
  void Function(String message)? onDiagnostic;
  String? _lastError;
  @override
  String? get lastError => _lastError;
  @override
  bool get isRunning => _running;
  int _generation = 0;
  Future<void> _lifecycle = Future.value();

  Future<void> _serialize(Future<void> Function() operation) {
    final result = _lifecycle.then((_) => operation());
    _lifecycle = result.catchError((Object _) {});
    return result;
  }

  @override
  Future<void> start(
    String deviceId,
    int port,
    void Function(String, List<LanEndpoint>) found,
  ) => _serialize(() => _start(deviceId, port, found));

  Future<void> _start(
    String deviceId,
    int port,
    void Function(String, List<LanEndpoint>) found,
  ) async {
    await _stop();
    final generation = _generation;
    final broadcast = BonsoirBroadcast(
      printLogs: false,
      service: BonsoirService(
        name: 'AIcove-${deviceId.substring(0, deviceId.length.clamp(0, 8))}',
        type: '_aicove-sync._tcp',
        port: port,
        attributes: {'device': deviceId, 'v': '1'},
      ),
    );
    final discovery = BonsoirDiscovery(
      type: '_aicove-sync._tcp',
      printLogs: false,
    );
    _broadcast = broadcast;
    _discovery = discovery;
    var started = false;
    var notified = false;
    void stopped([String reason = 'stopped']) {
      if (generation != _generation) return;
      _running = false;
      onDiagnostic?.call('自动发现（Bonjour/mDNS）已停止：$reason');
      // Startup failures belong to start()'s caller, not its recovery loop.
      if (!started || notified) return;
      notified = true;
      onStopped?.call();
    }

    try {
      await broadcast.initialize();
      if (generation != _generation) return;
      _running = true;
      _lastError = null;
      _broadcastEvents = broadcast.eventStream!.listen(
        (event) {
          if (event is BonsoirBroadcastStoppedEvent) stopped('广播服务已停止');
        },
        onError: (Object error) => stopped('广播事件异常 (${error.runtimeType})'),
        onDone: () => stopped('广播事件流结束'),
      );
      await broadcast.start().timeout(_startTimeout);
      await discovery.initialize();
      if (generation != _generation) return;
      _events = discovery.eventStream!.listen(
        (event) {
          if (generation != _generation) return;
          if (event is BonsoirDiscoveryStoppedEvent) stopped('扫描发现已停止');
          if (event is BonsoirDiscoveryServiceFoundEvent) {
            event.service.resolve(discovery.serviceResolver);
          }
          if (event is BonsoirDiscoveryServiceResolvedEvent ||
              event is BonsoirDiscoveryServiceUpdatedEvent) {
            final service = event.service;
            final id = service?.attributes['device'];
            if (id == null ||
                id == deviceId ||
                service!.attributes['v'] != '1' ||
                service.port <= 0 ||
                service.port > 65535) {
              return;
            }
            final endpoints = service.hostAddresses
                .where(lanAddress)
                .map((host) => LanEndpoint(host, service.port))
                .toList();
            if (endpoints.isNotEmpty) {
              onDiagnostic?.call(
                '广播发现设备 $id -> ${endpoints.map((e) => '${e.host}:${e.port}').join(', ')}',
              );
              found(id, endpoints);
            }
          }
        },
        onError: (Object error) => stopped('发现事件异常 (${error.runtimeType})'),
        onDone: () => stopped('发现事件流结束'),
      );
      await discovery.start();
      if (!_running) throw StateError('Bonjour stopped during startup');
      started = true;
      onDiagnostic?.call('自动发现（Bonjour/mDNS）已就绪，监听端口 $port');
    } catch (error) {
      _lastError = '${error.runtimeType}: $error';
      onDiagnostic?.call('自动发现（Bonjour/mDNS）启动失败：${error.runtimeType}');
      await _stop();
      rethrow;
    }
  }

  @override
  Future<void> stop() => _serialize(_stop);

  Future<void> _stop() async {
    ++_generation;
    _running = false;
    await _events?.cancel();
    _events = null;
    await _broadcastEvents?.cancel();
    _broadcastEvents = null;
    final b = _broadcast, d = _discovery;
    _broadcast = null;
    _discovery = null;
    try {
      if (d?.isReady == true) await d!.stop();
    } catch (_) {
      /* Platform already stopped. */
    }
    try {
      if (b?.isReady == true) await b!.stop();
    } catch (_) {
      /* Platform already stopped. */
    }
  }
}
