import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aicove_flutter/src/ui/features/settings/pages/add_provider_sheet.dart';
import 'package:aicove_flutter/src/ui/features/settings/pages/provider_detail_page.dart';
import 'package:aicove_flutter/src/ui/features/settings/widgets/tts_request_template_editor.dart';
import 'package:aicove_flutter/src/ui/shared/widgets/index.dart'
    show MoeChoiceChip;
import 'package:aicove_flutter/src/ui/theme/tokens.dart';

const capture = bool.fromEnvironment('WRITE_TTS_FORMAT_PREVIEW');

void main() {
  setUpAll(() async {
    if (!capture) return;
    final font = FontLoader('TtsPreview');
    font.addFont(
      File(
        '/System/Library/Fonts/STHeiti Medium.ttc',
      ).readAsBytes().then(ByteData.sublistView),
    );
    await font.load();
    await (FontLoader('packages/lucide_icons/Lucide')
          ..addFont(
            rootBundle.load('packages/lucide_icons/assets/lucide.ttf'),
          ))
        .load();
    await (FontLoader('packages/cupertino_icons/CupertinoIcons')
          ..addFont(
            rootBundle.load(
              'packages/cupertino_icons/assets/CupertinoIcons.ttf',
            ),
          ))
        .load();
    final icons = FontLoader('MaterialIcons');
    icons.addFont(
      File(
        '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
      ).readAsBytes().then(ByteData.sublistView),
    );
    await icons.load();
    final mono = FontLoader('monospace');
    mono.addFont(
      File(
        '/System/Library/Fonts/Menlo.ttc',
      ).readAsBytes().then(ByteData.sublistView),
    );
    await mono.load();
  });

  Widget wrap(Widget child, {Key? boundaryKey}) => ProviderScope(
    child: RepaintBoundary(
      key: boundaryKey,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          fontFamily: capture ? 'TtsPreview' : null,
          extensions: [MoeColors.light()],
        ),
        home: Scaffold(body: child),
      ),
    ),
  );

  Future<void> snapshot(WidgetTester tester, GlobalKey key, String name) async {
    if (!capture) return;
    await tester.runAsync(() async {
      final image =
          await (key.currentContext!.findRenderObject()
                  as RenderRepaintBoundary)
              .toImage(pixelRatio: 2);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      final file = File('../../scratch/tts-format-fix-preview/$name.png');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(data!.buffer.asUint8List());
      image.dispose();
    });
  }

  for (final width in [360.0, 390.0, 1000.0]) {
    testWidgets('屏幕宽度($width)添加语音供应商无需横向拖动即可点选全部格式与自定义 REST 模板', (tester) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        wrap(RepaintBoundary(key: boundary, child: const AddProviderSheet())),
      );
      await tester.tap(find.text('语音'));
      await tester.pumpAndSettle();

      for (final label in ['OpenAI', 'MiniMax', '阿里云', 'Fish Audio', '自定义 REST']) {
        expect(find.text(label).hitTestable(), findsOneWidget);
      }
      expect(find.text('硅基流动'), findsNothing);

      // 不允许任何横向拖拽，直接点击「自定义 REST」
      await tester.tap(find.text('自定义 REST'));
      await tester.pumpAndSettle();

      expect(find.text('API 路径'), findsNothing);
      expect(find.text('请求模板').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      if (width == 390.0) {
        await snapshot(tester, boundary, 'add-tts-formats-390');
      }

      // 识别格式数量更多，在窄屏同样完整平铺不溢出
      await tester.tap(find.text('识别'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  for (final width in [360.0, 390.0]) {
    testWidgets('窄屏($width)内置 Fish Audio 详情页 API 格式弹窗完整展示且可切换为自定义 REST', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final boundary = GlobalKey();
      await tester.pumpWidget(
        wrap(
          const ProviderDetailPage(providerId: 'fish_audio'),
          boundaryKey: boundary,
        ),
      );
      await tester.pumpAndSettle();

      await tester.dragUntilVisible(
        find.text('API 格式'),
        find.byType(SingleChildScrollView).first,
        const Offset(0, -160),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('API 格式'));
      await tester.pumpAndSettle();

      for (final label in ['OpenAI', 'MiniMax', '阿里云', 'Fish Audio', '自定义 REST']) {
        expect(find.text(label).hitTestable(), findsOneWidget);
      }
      final fishChip = tester.widget<MoeChoiceChip>(
        find.widgetWithText(MoeChoiceChip, 'Fish Audio'),
      );
      expect(fishChip.selected, isTrue);
      if (width == 390.0) {
        await snapshot(tester, boundary, 'fish-audio-format-sheet-390');
      }

      await tester.tap(find.text('自定义 REST'));
      await tester.pumpAndSettle();
      // 关闭底部弹窗触发 MoeAutoSaveForm 保存
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();

      expect(find.text('请求模板'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('请求模板编辑器校验 body 并返回模板', (tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Map<String, dynamic>? result;
    final boundary = GlobalKey();
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await showTtsRequestTemplateEditor(context, const {});
            },
            child: const Text('open'),
          ),
        ),
        boundaryKey: boundary,
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('tts-request-template-json'));
    expect(
      tester.widget<TextField>(field).controller!.text,
      contains('"input": "{text}"'),
    );
    await snapshot(tester, boundary, 'template-editor-390');

    await tester.enterText(field, '{"path": "/a"}');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('缺少 body 对象'), findsOneWidget);

    await tester.enterText(field, '{"path": "/a", "body": {"t": "{text}"}}');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(result, {
      'path': '/a',
      'body': {'t': '{text}'},
    });
  });
}
