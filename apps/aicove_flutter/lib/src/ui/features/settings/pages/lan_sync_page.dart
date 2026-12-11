import 'dart:io' show Platform;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pretty_qr_code/pretty_qr_code.dart';
import '../../../../features/sync/domain/lan_contract.dart';
import '../../../../features/sync/domain/lan_sync_port.dart';
import '../../../../features/sync/providers/lan_sync_provider.dart';
import '../../../shared/animations/parallax_slide_page_route.dart';
import '../../../shared/widgets/index.dart';
import '../../../theme/tokens.dart';
import 'lan_scan_page.dart';
import 'log_viewer_page.dart' show LogViewerExportService, SaveLogFileCallback;
import '../../../../features/sync/data/device_names.dart';

class LanSyncPage extends ConsumerStatefulWidget {
  const LanSyncPage({super.key, this.saveLogFile});

  final SaveLogFileCallback? saveLogFile;
  @override
  ConsumerState<LanSyncPage> createState() => _LanSyncPageState();
}

class _LanSyncPageState extends ConsumerState<LanSyncPage> {
  final _name = TextEditingController(), _code = TextEditingController();
  final _saveName = MoeAutoSaveController();
  bool _seeded = false, _action = false;
  @override
  void dispose() {
    _saveName.dispose();
    _name.dispose();
    _code.dispose();
    super.dispose();
  }

  bool _showItems = false;
  int _itemLimit = 30;
  List<List<LanRevision>>? _cachedConflicts;
  Map<String, List<(LanRevision, List<String>)>>? _cachedByDevice;

  Future<void> _run(
    Future<void> Function(LanSyncPort) operation, {
    bool offerDiagnosticsOnError = true,
  }) async {
    if (_action) return;
    setState(() => _action = true);
    var shouldExportDiagnostics = false;
    try {
      final port = await ref.read(lanSyncPortProvider.future);
      if (!await _saveName.flush()) return;
      await operation(port);
    } catch (e) {
      if (mounted) {
        final message = e is LanSyncFailure ? e.message : '操作未完成，请稍后重试';
        if (offerDiagnosticsOnError) {
          shouldExportDiagnostics =
              await showMeoTalkConfirm(
                context: context,
                title: '操作未完成',
                message: message,
                hint: '可在两台设备上分别导出连接日志，放在一起比对网络配置。',
                cancelText: '知道了',
                confirmText: '导出连接日志',
              ) ==
              true;
        } else {
          await showMeoTalkAlert(
            context: context,
            title: '操作未完成',
            message: message,
          );
        }
      }
    } finally {
      if (mounted) setState(() => _action = false);
    }
    if (shouldExportDiagnostics && mounted) {
      await _exportDiagnostics();
    }
  }

  Future<void> _exportDiagnostics() => _run(
    (port) async {
      final content = await port.buildConnectionDiagnostics();
      final customSave = widget.saveLogFile;
      final initialDirectory = customSave != null
          ? null
          : await LogViewerExportService.resolveInitialDirectory();
      final result = await LogViewerExportService.exportTextFile(
        content: content,
        fileName: LogViewerExportService.buildLanDiagnosticFileName(
          deviceName: port.state.name,
        ),
        dialogTitle: '导出局域网连接日志',
        initialDirectory: initialDirectory,
        // Test callbacks inspect the exported bytes without writing to host disk.
        writeBytesInPicker: customSave != null
            ? true
            : (Platform.isAndroid || Platform.isIOS),
        saveFile: customSave ?? FilePicker.platform.saveFile,
      );
      if (result != null && mounted) {
        MoeToast.success(context, '已导出连接日志：${result.fileName}');
      }
    },
    offerDiagnosticsOnError: false,
  );

  Future<void> _image() => _run((port) async {
    final files = await FilePicker.platform.pickFiles(
      type: FileType.image,
      withData: true,
    );
    final bytes = files?.files.single.bytes;
    if (bytes == null) return;
    await port.pair(await port.decodeQr(bytes));
  });

  Future<void> _scan() async {
    final code = await Navigator.of(
      context,
    ).push<String>(ParallaxSlidePageRoute(page: const LanScanPage()));
    if (code != null && mounted) await _run((port) => port.pair(code));
  }

  Future<void> _forget(LanPeerView peer) async {
    final approved = await showMeoTalkDialog(
      context: context,
      title: '取消与${peer.name}的配对？',
      content: const Text('本机历史保留；对方将无法继续读取或同步本机数据。'),
      cancelText: '保留',
      confirmText: '取消配对',
      isDanger: true,
    );
    if (approved == true) await _run((port) => port.forget(peer.id));
  }

  Future<void> _conflict(List<LanRevision> versions) async {
    final selected = await showDialog<LanRevision>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (context) => MeoTalkDialog(
        title: '选择保留的版本',
        cancelText: '稍后处理',
        showConfirmButton: false,
        onCancel: () => Navigator.pop(context),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('两端同时修改了这份内容。选择后，两端会采用这一份；其它版本仍保留在同步记录中。'),
            for (final version in versions) ...[
              const SizedBox(height: 12),
              MoeContentSurface(
                radius: 16,
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      _versionSource(version, versions),
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: MoeFontWeights.emphasis,
                        color: context.moeColors.text,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      _description(version),
                      maxLines: 8,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 10),
                    MoeSecondaryButton(
                      label: '采用这一份',
                      size: MoeSecondaryButtonSize.sm,
                      onPressed: () => Navigator.pop(context, version),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
    if (selected != null) {
      await _run(
        (port) =>
            port.resolve([(selected, versions.map((v) => v.hash).toList())]),
      );
    }
  }

  String _description(LanRevision version) {
    if (version.deleted) return '删除版本';
    final row = version.payload['row'];
    if (row is Map) {
      if (version.kind == 'messages') {
        return row['content']?.toString() ?? '聊天内容';
      }
      final name = row['display_name'] ?? row['title'] ?? row['name'] ?? '设置';
      final wallpaper = row['chat_background_image'];
      return '$name${wallpaper is String && wallpaper.isNotEmpty ? '\n已设置壁纸' : ''}';
    }
    if (version.kind == 'plugin_presets') {
      final text = version.payload['json_value']?.toString() ?? '预设文件';
      return text.length > 600 ? '${text.substring(0, 600)}…' : text;
    }
    return '模型或插件设置：${version.id}';
  }

  /// Devices whose counter in [version] is ahead of every other version.
  Set<String> _authors(LanRevision version, List<LanRevision> versions) {
    final versionHash = version.hash;
    final others = [
      for (final v in versions)
        if (v.hash != versionHash) v,
    ];
    return {
      for (final entry in version.vector.entries)
        if (others.every(
          (other) => (other.vector[entry.key] ?? 0) < entry.value,
        ))
          entry.key,
    };
  }

  String _deviceName(String id) {
    final state = ref.read(lanSyncStateProvider).valueOrNull;
    return deviceLabel(
      id,
      ownId: state?.deviceId,
      ownName: state?.name,
      names: ref.read(deviceNamesProvider).valueOrNull ?? const {},
      peerNames: {
        for (final p in state?.peers ?? <LanPeerView>[]) p.id: p.name,
      },
    );
  }

  String _versionSource(LanRevision version, List<LanRevision> versions) {
    final names = _authors(version, versions).map(_deviceName).toSet();
    return names.isEmpty
        ? '原有版本'
        : names.length == 1
        ? '来自${names.single}'
        : '多台设备合并的版本';
  }

  bool _sameConflicts(
    List<List<LanRevision>> a,
    List<List<LanRevision>> b,
  ) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final left = a[i], right = b[i];
      if (left.length != right.length) return false;
      for (var j = 0; j < left.length; j++) {
        if (left[j].hash != right[j].hash) return false;
      }
    }
    return true;
  }

  /// The version each device alone wrote, per conflict, for one-tap resolving.
  Map<String, List<(LanRevision, List<String>)>> _byDevice(
    List<List<LanRevision>> conflicts,
  ) {
    final cachedConflicts = _cachedConflicts;
    final cachedByDevice = _cachedByDevice;
    if (cachedConflicts != null &&
        cachedByDevice != null &&
        _sameConflicts(cachedConflicts, conflicts)) {
      return cachedByDevice;
    }
    final result = <String, List<(LanRevision, List<String>)>>{};
    for (final versions in conflicts) {
      final hashes = versions.map((v) => v.hash).toList();
      for (final version in versions) {
        final authors = _authors(version, versions);
        if (authors.length == 1) {
          result.putIfAbsent(authors.single, () => []).add((version, hashes));
        }
      }
    }
    _cachedConflicts = conflicts;
    _cachedByDevice = result;
    return result;
  }

  Future<void> _useDevice(
    String name,
    List<(LanRevision, List<String>)> choices,
    int total,
  ) async {
    final approved = await showMeoTalkConfirm(
      context: context,
      title: '以「$name」为准？',
      message: choices.length == total
          ? '全部 $total 项都采用这台设备的版本。'
          : '采用这台设备的 ${choices.length} 项；其余 ${total - choices.length} 项它没有修改，继续留在列表里。',
      hint: '被替换的版本不会被删除，仍保留在同步记录中。',
      confirmText: '开始处理',
    );
    if (approved == true) await _run((port) => port.resolve(choices));
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(lanSyncStateProvider);
    final names = ref.watch(deviceNamesProvider).valueOrNull ?? const {};
    final state = async.valueOrNull;
    if (state != null && !_seeded) {
      _seeded = true;
      _name.text = state.name;
      _saveName.configure(
        fields: [_name],
        snapshot: () => _name.text,
        save: () async {
          final port = await ref.read(lanSyncPortProvider.future);
          await port.setName(_name.text);
          if (port.state.error != null) throw LanSyncFailure(port.state.error!);
        },
      );
    }
    final colors = context.moeColors;
    final hasConnectionError =
        state != null &&
        (state.error != null || state.peers.any((peer) => peer.error != null));
    return MoeAutoSaveScope(
      controller: _saveName,
      child: MoePageScaffold(
        extendBodyBehindAppBar: true,
        appBar: const MoeAppBar(title: '局域网同步', showBackButton: true),
        body: Builder(
          builder: (context) => SingleChildScrollView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: moeUnderBarPadding(
              context,
              const EdgeInsets.fromLTRB(16, 8, 16, 32),
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 620),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text('两台设备连接同一 Wi-Fi 或热点即可直接同步。'),
                    const SizedBox(height: 16),
                    if (state == null) ...[
                      if (async.hasError) const Text('局域网同步初始化失败，请重试'),
                      if (async.isLoading)
                        const Center(child: CircularProgressIndicator()),
                      MoeSecondaryButton(
                        label: '重新加载',
                        size: MoeSecondaryButtonSize.sm,
                        onPressed: () => ref.invalidate(lanSyncPortProvider),
                      ),
                    ] else ...[
                      MoeSettingsGroup(
                        margin: EdgeInsets.zero,
                        children: [
                          MoeSettingsRow(
                            label: '开启局域网同步',
                            subtitle: '关闭后停止连接，本机数据保留',
                            trailingType: MoeSettingsRowTrailing.switchControl,
                            switchValue: state.enabled,
                            onSwitchChanged: _action
                                ? null
                                : (v) => _run((port) => port.setEnabled(v)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      MoeTextField(
                        controller: _name,
                        label: '本机名称',
                        enabled: !_action,
                        onSubmitted: (_) => _saveName.flush(),
                      ),
                      if (state.error != null)
                        Text(
                          state.error!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      if (state.notice != null)
                        Text(
                          state.notice!,
                          style: TextStyle(color: colors.muted),
                        ),
                      if (state.enabled) ...[
                        const SizedBox(height: 20),
                        Text(
                          '添加另一台设备',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: 10),
                        MoePrimaryButton(
                          label: '显示配对码',
                          onPressed: _action
                              ? null
                              : () => _run((port) => port.invite()),
                        ),
                        if (state.invitation != null) ...[
                          const SizedBox(height: 12),
                          Center(
                            child: Container(
                              color: Colors.white,
                              padding: const EdgeInsets.all(12),
                              width: 244,
                              child: PrettyQrView.data(data: state.invitation!),
                            ),
                          ),
                          if (state.pin != null) ...[
                            const SizedBox(height: 12),
                            Text(
                              '${state.pin!.substring(0, 3)} ${state.pin!.substring(3)}',
                              textAlign: TextAlign.center,
                              style: Theme.of(context).textTheme.headlineMedium
                                  ?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 6,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                            ),
                          ],
                          const SizedBox(height: 6),
                          const Text(
                            '在另一台设备上扫一扫，或输入这 6 位数字；十分钟内有效，只能用一次。',
                            textAlign: TextAlign.center,
                          ),
                          IntrinsicWidth(
                            child: MoeSecondaryButton(
                              label: '复制配对码',
                              icon: Icons.copy_outlined,
                              size: MoeSecondaryButtonSize.sm,
                              onPressed: () => Clipboard.setData(
                                ClipboardData(text: state.invitation!),
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        MoeTextField(
                          controller: _code,
                          label: '输入 6 位数字，或粘贴配对码',
                          maxLines: 3,
                          minLines: 1,
                          enabled: !_action,
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            IntrinsicWidth(
                              child: MoePrimaryButton(
                                label: '连接设备',
                                size: MoePrimaryButtonSize.sm,
                                onPressed: _action
                                    ? null
                                    : () => _run((port) async {
                                        await port.pair(_code.text);
                                        _code.clear();
                                      }),
                              ),
                            ),
                            if (LanScanPage.supported)
                              IntrinsicWidth(
                                child: MoeSecondaryButton(
                                  label: '扫一扫',
                                  icon: Icons.qr_code_scanner,
                                  size: MoeSecondaryButtonSize.sm,
                                  onPressed: _action ? null : _scan,
                                ),
                              ),
                            IntrinsicWidth(
                              child: MoeSecondaryButton(
                                label: '导入二维码',
                                icon: Icons.image_outlined,
                                size: MoeSecondaryButtonSize.sm,
                                onPressed: _action ? null : _image,
                              ),
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 24),
                      Text(
                        '已配对设备',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 8),
                      if (state.peers.isEmpty)
                        const Text('还没有配对设备，现有历史会在首次连接时合并。'),
                      for (final peer in state.peers)
                        Card(
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Text(
                                  names[peer.id] ?? peer.name,
                                  style: Theme.of(context).textTheme.titleSmall,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  peer.pending
                                      ? (peer.incoming
                                            ? '请求与你配对，请确认设备名称'
                                            : '等待对方确认')
                                      : peer.error ??
                                            (peer.online
                                                ? '已连接${peer.lastSync == null ? '' : ' · 最近同步 ${_time(peer.lastSync!)}'}'
                                                : '等待设备上线'),
                                ),
                                Wrap(
                                  spacing: 8,
                                  children: [
                                    if (peer.pending && peer.incoming)
                                      IntrinsicWidth(
                                        child: MoePrimaryButton(
                                          label: '确认配对',
                                          size: MoePrimaryButtonSize.sm,
                                          onPressed: _action || !state.enabled
                                              ? null
                                              : () => _run(
                                                  (port) =>
                                                      port.approve(peer.id),
                                                ),
                                        ),
                                      ),
                                    IntrinsicWidth(
                                      child: MoeSecondaryButton(
                                        label: '取消配对',
                                        size: MoeSecondaryButtonSize.sm,
                                        onPressed: _action
                                            ? null
                                            : () => _forget(peer),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (state.enabled && state.peers.isNotEmpty)
                        MoePrimaryButton(
                          label: state.busy ? '正在同步…' : '立即同步',
                          onPressed: _action || state.busy
                              ? null
                              : () => _run((port) => port.synchronize()),
                        ),
                      if (state.busy || state.progressLabel != null) ...[
                        const SizedBox(height: 12),
                        LinearProgressIndicator(
                          value: state.progress,
                          minHeight: 6,
                          color: colors.focus,
                          backgroundColor: colors.borderLight,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                state.progressLabel ?? '正在同步…',
                                style: TextStyle(color: colors.muted),
                              ),
                            ),
                            if (state.progress != null)
                              Text(
                                '${(state.progress!.clamp(0.0, 1.0) * 100).round()}%',
                                style: TextStyle(
                                  color: colors.muted,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ],
                      if (state.pendingFiles > 0)
                        Text('${state.pendingFiles} 份附件等待传输'),
                      if (state.unavailableFiles > 0)
                        Text('${state.unavailableFiles} 份历史附件的原文件暂不可用'),
                      if (hasConnectionError) ...[
                        const SizedBox(height: 16),
                        MoeContentSurface(
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(
                                '连不上另一台设备？请在两台设备上分别点下面按钮导出连接日志，放在一起就能看出哪里不一致。',
                                style: TextStyle(color: colors.textSecondary),
                              ),
                              const SizedBox(height: 10),
                              Align(
                                alignment: Alignment.centerLeft,
                                child: MoeSecondaryButton(
                                  label: '一键导出连接日志',
                                  icon: Icons.download_outlined,
                                  size: MoeSecondaryButtonSize.sm,
                                  onPressed: _action ? null : _exportDiagnostics,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      if (state.conflicts.isNotEmpty) ...[
                        const SizedBox(height: 20),
                        Text(
                          '需要选择的内容',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '共 ${state.conflicts.length} 项被多台设备同时修改。选择一台设备，以它的版本为准一次处理完。',
                          style: TextStyle(color: colors.muted),
                        ),
                        const SizedBox(height: 12),
                        for (final MapEntry(key: id, value: choices)
                            in _byDevice(state.conflicts).entries) ...[
                          MoeSettingsGroup(
                            margin: EdgeInsets.zero,
                            padding: const EdgeInsets.all(16),
                            children: [
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Text(
                                    _deviceName(id),
                                    style: Theme.of(
                                      context,
                                    ).textTheme.titleMedium,
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    '${choices.length} 项修改与其他设备不同',
                                    style: TextStyle(color: colors.muted),
                                  ),
                                  const SizedBox(height: 12),
                                  MoeSecondaryButton(
                                    label: '以此设备为准处理差异',
                                    enabled: !_action,
                                    onPressed: () => _useDevice(
                                      _deviceName(id),
                                      choices,
                                      state.conflicts.length,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                        ],
                        if (state.conflicts.length > 5)
                          MoeSecondaryButton(
                            label: _showItems ? '收起逐项列表' : '逐项选择',
                            enabled: !_action,
                            onPressed: () => setState(() {
                              _showItems = !_showItems;
                              if (!_showItems) _itemLimit = 30;
                            }),
                          ),
                        if (state.conflicts.length <= 5 || _showItems) ...[
                          for (final conflict in state.conflicts.take(
                            _itemLimit,
                          ))
                            ListTile(
                              contentPadding: EdgeInsets.zero,
                              title: Text(
                                conflict.first.kind == 'messages'
                                    ? '聊天同时被修改'
                                    : '设置或预设同时被修改',
                              ),
                              subtitle: Text(
                                _description(conflict.first),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              trailing: const Icon(Icons.chevron_right),
                              onTap: _action ? null : () => _conflict(conflict),
                            ),
                          if (state.conflicts.length > _itemLimit)
                            MoeSecondaryButton(
                              label: '继续显示',
                              size: MoeSecondaryButtonSize.sm,
                              enabled: !_action,
                              onPressed: () =>
                                  setState(() => _itemLimit += 30),
                            ),
                        ],
                      ],
                      if (!hasConnectionError) ...[
                        const SizedBox(height: 20),
                        Text(
                          '连不上设备时，可在两台设备上分别导出连接日志进行比对。',
                          style: TextStyle(color: colors.muted),
                        ),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: MoeSecondaryButton(
                            label: '一键导出连接日志',
                            icon: Icons.download_outlined,
                            size: MoeSecondaryButtonSize.sm,
                            onPressed: _action ? null : _exportDiagnostics,
                          ),
                        ),
                      ],
                      const SizedBox(height: 20),
                      Text(
                        '“通用”设置只保存在本机。角色、聊天、模型、插件和预设会参与同步。',
                        style: TextStyle(color: colors.muted),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _time(DateTime time) =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
}
