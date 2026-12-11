import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:aicove_flutter/src/features/sync/domain/lan_contract.dart';
import 'package:aicove_flutter/src/features/sync/domain/lan_sync_port.dart';
import 'package:aicove_flutter/src/features/sync/data/lan_transport.dart';
import 'package:aicove_flutter/src/features/sync/providers/lan_sync_provider.dart';
import 'package:aicove_flutter/src/ui/features/settings/pages/lan_sync_page.dart';
import 'package:aicove_flutter/src/ui/features/settings/pages/log_viewer_page.dart'
    show SaveLogFileCallback;
import 'package:aicove_flutter/src/ui/theme/tokens.dart';
import 'package:aicove_flutter/src/ui/theme/skin_provider.dart';
import 'package:aicove_flutter/src/ui/theme/skins/moetalk_skin.dart';

class PreviewLanPort implements LanSyncPort {
  PreviewLanPort(
    this.state, {
    this.diagnosticReport = 'AIcove 局域网同步连接诊断报告\n测试报告正文',
    this.syncError,
  });
  @override
  LanSyncState state;
  final String diagnosticReport;
  final Object? syncError;
  final _changes = StreamController<LanSyncState>.broadcast();
  final actions = <String>[];
  @override
  Stream<LanSyncState> get changes => _changes.stream;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> close() => _changes.close();
  @override
  Future<void> setEnabled(bool value) async {
    actions.add('enabled:$value');
  }

  @override
  Future<void> setName(String value) async {
    actions.add('name:$value');
  }

  @override
  Future<void> invite() async {
    actions.add('invite');
  }

  @override
  Future<void> pair(String value) async {
    actions.add('pair:$value');
  }

  @override
  Future<String> decodeQr(Uint8List bytes) async => 'code';
  @override
  Future<void> approve(String id) async {
    actions.add('approve:$id');
  }

  @override
  Future<void> forget(String id) async {
    actions.add('forget:$id');
  }

  @override
  Future<void> synchronize() async {
    actions.add('sync');
    if (syncError != null) throw syncError!;
  }

  @override
  Future<String> buildConnectionDiagnostics() async {
    actions.add('diagnostics');
    return diagnosticReport;
  }

  @override
  Future<void> resolve(
    List<(LanRevision selected, List<String> previewHashes)> choices,
  ) async {
    for (final (selected, _) in choices) {
      actions.add('resolve:${selected.hash}');
    }
  }

  @override
  Future<void> foreground(bool active) async {}
}

void main() {
  const capture = bool.fromEnvironment('WRITE_LAN_PREVIEW');
  Future<void> mount(
    WidgetTester tester,
    PreviewLanPort port,
    double width, {
    GlobalKey? boundary,
    SaveLogFileCallback? saveLogFile,
  }) async {
    tester.view.physicalSize = Size(width, 980);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(port.close);
    await tester.pumpWidget(
      ProviderScope(
        key: ValueKey(port),
        overrides: [
          lanSyncPortProvider.overrideWith((ref) async => port),
          lanSyncStateProvider.overrideWith((ref) async* {
            yield port.state;
            yield* port.changes;
          }),
        ],
        child: SkinScope(
          skin: const MoeTalkSkin(),
          child: MaterialApp(
            theme: ThemeData(
              fontFamily: capture ? 'Preview' : null,
              extensions: [MoeColors.light()],
            ),
            home: RepaintBoundary(
              key: boundary,
              child: LanSyncPage(saveLogFile: saveLogFile),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final width in [360.0, 1040.0]) {
    testWidgets('shared LAN page actions and no overflow at $width', (
      tester,
    ) async {
      final port = PreviewLanPort(
        const LanSyncState(
          enabled: true,
          name: '我的电脑',
          peers: [LanPeerView('phone', '我的手机', pending: true, incoming: true)],
        ),
      );
      await mount(tester, port, width);
      expect(find.text('局域网同步'), findsOneWidget);
      await tester.tap(find.text('显示配对码'));
      await tester.pumpAndSettle();
      expect(port.actions, contains('invite'));
      await tester.ensureVisible(find.text('确认配对'));
      await tester.tap(find.text('确认配对'));
      await tester.pumpAndSettle();
      expect(port.actions, contains('approve:phone'));
      await tester.tap(find.text('取消配对'));
      await tester.pumpAndSettle();
      expect(find.text('取消与我的手机的配对？'), findsOneWidget);
      await tester.tap(find.text('保留'));
      await tester.pumpAndSettle();
      expect(port.actions.any((a) => a.startsWith('forget:')), false);
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets('host shows a six-digit code and the joiner can type it', (
    tester,
  ) async {
    final port = PreviewLanPort(
      const LanSyncState(
        enabled: true,
        name: '电脑',
        invitation: 'aicove-lan://pair?v=1&data=e30',
        pin: '048213',
      ),
    );
    await mount(tester, port, 360);
    expect(find.text('048 213'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, '048 213');
    await tester.ensureVisible(find.text('连接设备'));
    await tester.tap(find.text('连接设备'));
    await tester.pumpAndSettle();
    expect(port.actions, contains('pair:048 213'));
    expect(find.text('拍摄二维码'), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('LAN page supports large text and name edits auto-save', (
    tester,
  ) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final port = PreviewLanPort(const LanSyncState(enabled: true, name: '电脑'));
    await mount(tester, port, 360);
    await tester.enterText(find.byType(TextField).first, '家里的电脑');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(port.actions, contains('name:家里的电脑'));
    expect(find.text('保存名称'), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'joining device waits for remote confirmation instead of approving itself',
    (tester) async {
      final port = PreviewLanPort(
        const LanSyncState(
          enabled: true,
          name: '手机',
          peers: [LanPeerView('pc', '电脑', pending: true)],
        ),
      );
      await mount(tester, port, 360);
      expect(find.text('等待对方确认'), findsOneWidget);
      expect(find.text('确认配对'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('choosing a device resolves all of its versions at once', (
    tester,
  ) async {
    LanRevision rev(String id, String device, String text) => LanRevision(
      kind: 'messages',
      id: id,
      vector: {device: 2},
      payload: {
        'row': {'content': text},
      },
    );
    final port = PreviewLanPort(
      LanSyncState(
        enabled: true,
        name: '电脑',
        deviceId: 'pc',
        peers: const [LanPeerView('phone', '我的手机')],
        conflicts: [
          for (var i = 0; i < 8; i++)
            [rev('m$i', 'pc', '电脑$i'), rev('m$i', 'phone', '手机$i')],
        ],
      ),
    );
    await mount(tester, port, 360);
    expect(find.text('本机 · 电脑'), findsOneWidget);
    expect(find.text('手机0'), findsNothing);
    final button = find.text('以此设备为准处理差异').at(1);
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始处理'));
    await tester.pumpAndSettle();
    expect(port.actions.where((a) => a.startsWith('resolve:')), [
      for (var i = 0; i < 8; i++) 'resolve:${rev('m$i', 'phone', '手机$i').hash}',
    ]);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'conflict choice passes all preview hashes and correct complete revision',
    (tester) async {
      final a = LanRevision(
        kind: 'messages',
        id: 'id',
        vector: {'a': 1},
        payload: {
          'row': {'content': '手机编辑'},
        },
      );
      final b = LanRevision(
        kind: 'messages',
        id: 'id',
        vector: {'b': 1},
        payload: {
          'row': {'content': '电脑编辑'},
        },
      );
      final port = PreviewLanPort(
        LanSyncState(
          enabled: true,
          name: '电脑',
          conflicts: [
            [a, b],
          ],
        ),
      );
      await mount(tester, port, 360);
      await tester.ensureVisible(find.text('聊天同时被修改'));
      await tester.tap(find.text('聊天同时被修改'));
      await tester.pumpAndSettle();
      expect(find.text('手机编辑'), findsWidgets);
      expect(find.text('电脑编辑'), findsOneWidget);
      await tester.tap(find.text('采用这一份').last);
      await tester.pumpAndSettle();
      expect(port.actions, contains('resolve:${b.hash}'));
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'large conflict set builds lazily and still resolves all items by device',
    (tester) async {
      final padding = '长内容' * 400;
      LanRevision rev(int index, String device) => LanRevision(
        kind: 'messages',
        id: 'm$index',
        vector: {device: 2, 'base': 1},
        payload: {
          'row': {'content': '$device-$index-$padding'},
        },
      );
      final conflicts = [
        for (var i = 0; i < 300; i++) [rev(i, 'pc'), rev(i, 'phone')],
      ];
      final port = PreviewLanPort(
        LanSyncState(
          enabled: true,
          name: '电脑',
          deviceId: 'pc',
          peers: const [LanPeerView('phone', '我的手机')],
          conflicts: conflicts,
        ),
      );
      await mount(tester, port, 360);
      final expand = find.text('逐项选择');
      await tester.ensureVisible(expand);
      await tester.tap(expand);
      await tester.pumpAndSettle();
      // Only the initial batch (30 items) is built on expand, not all 300.
      expect(find.byType(ListTile).evaluate().length, 30);
      expect(find.text('继续显示'), findsOneWidget);
      await tester.tap(find.text('收起逐项列表'));
      await tester.pumpAndSettle();
      final resolveDevice = find.text('以此设备为准处理差异').at(1);
      await tester.ensureVisible(resolveDevice);
      await tester.tap(resolveDevice);
      await tester.pumpAndSettle();
      await tester.tap(find.text('开始处理'));
      await tester.pumpAndSettle();
      expect(
        port.actions.where((a) => a.startsWith('resolve:')).length,
        300,
      );
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('LAN page renders sync progress bar and stage label when busy', (
    tester,
  ) async {
    final port = PreviewLanPort(
      const LanSyncState(
        enabled: true,
        busy: true,
        progress: 0.6,
        progressLabel: '正在接收聊天与设置（60 / 100）',
        name: '我的电脑',
        peers: [LanPeerView('phone', '我的手机', online: true)],
        pendingFiles: 4,
      ),
    );
    await mount(tester, port, 360);
    expect(find.text('正在同步…'), findsOneWidget);
    expect(find.text('正在接收聊天与设置（60 / 100）'), findsOneWidget);
    expect(find.text('60%'), findsOneWidget);
    expect(find.text('4 份附件等待传输'), findsOneWidget);
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, closeTo(0.6, 0.001));
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'shows one-tap connection log export on error and in waiting state, plus from error dialog',
    (tester) async {
      String? exportedName;
      Uint8List? exportedBytes;
      Future<String?> fakeSave({
        String? dialogTitle,
        String? fileName,
        String? initialDirectory,
        FileType type = FileType.any,
        List<String>? allowedExtensions,
        Uint8List? bytes,
        bool lockParentWindow = false,
      }) async {
        exportedName = fileName;
        exportedBytes = bytes;
        return '/tmp/$fileName';
      }

      // 1) Error state on unreachable device shows troubleshooting card.
      final errorPort = PreviewLanPort(
        const LanSyncState(
          enabled: true,
          name: '我的Mac',
          peers: [
            LanPeerView(
              'phone',
              '一加手机',
              error: '设备暂不可达，请保持两端应用打开并连接同一 Wi-Fi 或热点',
            ),
          ],
        ),
        diagnosticReport: 'AIcove 局域网同步连接诊断报告\n本机名称: 我的Mac',
      );
      await mount(tester, errorPort, 390, saveLogFile: fakeSave);
      expect(find.text('一键导出连接日志'), findsOneWidget);
      await tester.ensureVisible(find.text('一键导出连接日志'));
      await tester.tap(find.text('一键导出连接日志'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 3));
      expect(errorPort.actions, contains('diagnostics'));
      expect(exportedName, startsWith('aicove_lan_diag_我的Mac_'));
      expect(utf8.decode(exportedBytes!), contains('本机名称: 我的Mac'));
      expect(tester.takeException(), isNull);

      // 2) Waiting device without error still offers export and dialog offers export on failure.
      exportedName = null;
      exportedBytes = null;
      final waitingPort = PreviewLanPort(
        const LanSyncState(
          enabled: true,
          name: '一加手机',
          peers: [LanPeerView('mac', '我的Mac')],
        ),
        diagnosticReport: 'AIcove 局域网同步连接诊断报告\n本机名称: 一加手机',
        syncError: const LanSyncFailure('设备暂不可达，请保持两端应用打开并连接同一 Wi-Fi 或热点'),
      );
      await mount(tester, waitingPort, 390, saveLogFile: fakeSave);
      expect(find.text('一键导出连接日志'), findsOneWidget);
      await tester.ensureVisible(find.text('立即同步'));
      await tester.tap(find.text('立即同步'));
      await tester.pumpAndSettle();
      expect(find.text('导出连接日志'), findsOneWidget);
      await tester.tap(find.text('导出连接日志'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 3));
      expect(waitingPort.actions, contains('diagnostics'));
      expect(exportedName, startsWith('aicove_lan_diag_一加手机_'));
      expect(utf8.decode(exportedBytes!), contains('本机名称: 一加手机'));
      expect(tester.takeException(), isNull);
    },
  );
  Future<void> loadPreviewFonts(WidgetTester tester) async {
    await tester.runAsync(() async {
      final loader = FontLoader('Preview')
        ..addFont(
          File(
            '/System/Library/Fonts/STHeiti Medium.ttc',
          ).readAsBytes().then(ByteData.sublistView),
        );
      await loader.load();
      final icons = FontLoader('MaterialIcons')
        ..addFont(
          File(
            '${Platform.environment['HOME']}/dev-sdks/flutter-3.44.6/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
          ).readAsBytes().then(ByteData.sublistView),
        );
      await icons.load();
    });
  }

  Future<void> writePreviewPng(
    WidgetTester tester,
    GlobalKey key,
    String fileName,
  ) async {
    final outDir =
        Platform.environment['PREVIEW_OUT_DIR'] ??
        '../../.codex-temp/lan-sync/previews';
    await tester.runAsync(() async {
      final boundary =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await boundary.toImage(pixelRatio: 2);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      final dir = Directory(outDir)..createSync(recursive: true);
      await File('${dir.path}/$fileName').writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
  }

  testWidgets('LAN diagnostics source rendered previews', (tester) async {
    if (!capture) return;
    await loadPreviewFonts(tester);
    final errorKey = GlobalKey();
    final errorPort = PreviewLanPort(
      const LanSyncState(
        enabled: true,
        name: '我的电脑',
        peers: [
          LanPeerView(
            'phone',
            '一加 13T',
            online: false,
            error: '设备暂不可达，请保持两端应用打开并连接同一 Wi-Fi 或热点',
          ),
        ],
      ),
    );
    await mount(tester, errorPort, 390, boundary: errorKey);
    await tester.ensureVisible(find.text('一键导出连接日志'));
    await tester.pumpAndSettle();
    await writePreviewPng(tester, errorKey, 'lan-diag-error-390.png');
    expect(tester.takeException(), isNull);

    final waitingKey = GlobalKey();
    final waitingPort = PreviewLanPort(
      const LanSyncState(
        enabled: true,
        name: '一加 13T',
        invitation: 'aicove-lan://pair?v=1&data=e30',
        pin: '048213',
      ),
    );
    await mount(tester, waitingPort, 390, boundary: waitingKey);
    await tester.ensureVisible(find.text('一键导出连接日志'));
    await tester.pumpAndSettle();
    await writePreviewPng(tester, waitingKey, 'lan-diag-waiting-390.png');
    expect(tester.takeException(), isNull);
  });
  for (final width in [360.0, 1040.0]) {
    testWidgets('LAN source rendered preview $width', (tester) async {
      if (!capture) return;
      await tester.runAsync(() async {
        final loader = FontLoader('Preview')
          ..addFont(
            File(
              '/System/Library/Fonts/STHeiti Medium.ttc',
            ).readAsBytes().then(ByteData.sublistView),
          );
        await loader.load();
        final icons = FontLoader('MaterialIcons')
          ..addFont(
            File(
              '${Platform.environment['HOME']}/dev-sdks/flutter-3.44.6/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
            ).readAsBytes().then(ByteData.sublistView),
          );
        await icons.load();
      });
      final key = GlobalKey();
      final code = LanInvitation(
        'preview-device',
        '我的电脑',
        base64UrlPreviewKey,
        DateTime.now().add(const Duration(minutes: 10)),
        [const LanEndpoint('192.168.1.10', 40123)],
      ).code;
      final port = PreviewLanPort(
        LanSyncState(
          enabled: true,
          busy: true,
          progress: 0.65,
          progressLabel: '正在接收聊天与设置（65 / 100）',
          pendingFiles: 3,
          name: '我的电脑',
          invitation: width == 1040 ? code : null,
          pin: width == 1040 ? '048213' : null,
          peers: [
            LanPeerView(
              'phone',
              '我的手机',
              online: true,
              lastSync: DateTime(2026, 10, 1, 14, 30),
            ),
          ],
          notice: '两端连接同一 Wi-Fi 或热点，配对后自动保持连接',
          deviceId: 'pc',
          conflicts: width == 360
              ? [
                  for (var i = 0; i < 12; i++)
                    [
                      for (final device in ['pc', 'phone'])
                        LanRevision(
                          kind: 'conversations',
                          id: 'r$i',
                          vector: {device: 2},
                          payload: {
                            'row': {'display_name': '角色$i'},
                          },
                        ),
                    ],
                ]
              : const [],
        ),
      );
      await mount(tester, port, width, boundary: key);
      if (width == 360) {
        await tester.drag(find.byType(Scrollable).first, const Offset(0, -900));
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);
      await tester.runAsync(() async {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await boundary.toImage(pixelRatio: 2);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        final dir = Directory('../../.codex-temp/lan-sync/previews')
          ..createSync(recursive: true);
        await File(
          '${dir.path}/lan-${width.toInt()}.png',
        ).writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
    });
  }
}

const base64UrlPreviewKey = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
