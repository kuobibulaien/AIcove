import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:aicove_flutter/src/core/utils/message_formatter.dart';
import 'package:aicove_flutter/src/features/settings/app_settings.dart';
import 'package:aicove_flutter/src/ui/theme/tokens.dart';
import 'package:aicove_flutter/src/ui/shared/widgets/index.dart';
import 'package:aicove_flutter/src/ui/features/settings/widgets/model_test_sheet.dart';

class _Settings extends AppSettingsNotifier {
  _Settings([this.data]);

  final AppSettings? data;
  final completers = <String, Completer<String>>{};
  var inFlight = 0;
  var maxInFlight = 0;

  @override
  Future<AppSettings> build() async => data ?? _testSettings;

  @override
  Future<String> testModel({
    required String providerId,
    required String apiKey,
    required String apiBaseUrl,
    required String modelId,
    Map<String, dynamic>? customConfig,
    ModelType modelType = ModelType.chat,
  }) {
    final completer = Completer<String>();
    completers[modelId] = completer;
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    return completer.future.whenComplete(() => inFlight--);
  }
}

final _models = List.generate(14, (i) => 'model-${i.toString().padLeft(2, '0')}');

final _testSettings = AppSettings(
  ttsEnabled: true,
  defaultModelName: 'provider_a:model-00',
  defaultPersonaPrompt: '',
  modelList: const <String>[],
  allKnownModels: const <String>[],
  modelDisplayNames: const <String, String>{'provider_a:model-00': 'Alpha Model'},
  modelTypes: const <String, String>{},
  modelConfigs: const <String, ModelConfig>{},
  apiKey: '',
  apiBaseUrl: 'https://api.openai.com/v1',
  imageGenerationEnabled: false,
  maxFileUploadMB: 10,
  contextWindowTokens: 272000,
  customModels: const <CustomModel>[],
  providers: <ProviderAuth>[
    ProviderAuth(
      id: 'provider_a',
      displayName: 'Provider A',
      apiKeys: const <String>['key-a'],
      apiBaseUrl: 'https://provider-a.example.com/v1',
      visibleModels: _models,
      models: _models,
      capabilities: const <String>['chat'],
    ),
  ],
  modelProviderMap: const <String, String>{},
  backendApiKey: '',
  messageChunkingEnabled: true,
  messageFormatConfig: const MessageFormatConfig(
    enableChunking: true,
    chunkPunctuations: <String>['。'],
    minSegmentLength: 1,
  ),
  textScaleFactor: 1.0,
  uiScaleFactor: 1.0,
  imagePreviewScale: 1.0,
  autoReplySettings: const AutoReplySettings(),
  globalBackgroundColor: GlobalBackgroundColor.white,
  chatBackgroundColor: ChatBackgroundColor.defaultColor,
  isDarkMode: false,
  useSystemTheme: true,
  accentColor: 'FC96AA',
  hideUserAvatar: false,
  defaultChatModels: const <String>['provider_a:model-00'],
);

ProviderAuth get _provider => _testSettings.providers.first;

void main() {
  setUpAll(() async {
    if (!const bool.fromEnvironment('WRITE_MODEL_TEST_PREVIEW')) return;
    for (final entry in {
      'Preview': '/System/Library/Fonts/STHeiti Medium.ttc',
      'packages/cupertino_icons/CupertinoIcons':
          'build/unit_test_assets/packages/cupertino_icons/assets/CupertinoIcons.ttf',
      'MaterialIcons':
          '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    }.entries) {
      final loader = FontLoader(entry.key);
      loader.addFont(
        File(entry.value).readAsBytes().then(ByteData.sublistView),
      );
      await loader.load();
    }
  });

  Future<_Settings> pumpSheet(
    WidgetTester tester, {
    bool dark = false,
    double width = 390,
    GlobalKey? capture,
    AppSettings? data,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 780);
    addTearDown(tester.view.reset);
    final settings = _Settings(data);
    final container = ProviderContainer(
      overrides: [appSettingsProvider.overrideWith(() => settings)],
    );
    addTearDown(container.dispose);
    await container.read(appSettingsProvider.future);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(
            brightness: dark ? Brightness.dark : Brightness.light,
            fontFamily:
                const bool.fromEnvironment('WRITE_MODEL_TEST_PREVIEW')
                    ? 'Preview'
                    : null,
            extensions: [dark ? MoeColors.dark() : MoeColors.light()],
          ),
          builder: capture == null
              ? null
              : (context, child) => RepaintBoundary(key: capture, child: child!),
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => Center(
                child: TextButton(
                  onPressed: () => showModelTestSheet(
                    context,
                    ref,
                    provider: _provider,
                    apiKey: 'key-a',
                  ),
                  child: const Text('打开测活'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开测活'));
    await tester.pumpAndSettle();
    return settings;
  }

  int loadingCount(WidgetTester tester) => tester
      .widgetList(find.byType(CircularProgressIndicator))
      .length;

  testWidgets('model test sheet scrolls and tests models concurrently', (
    tester,
  ) async {
    final settings = await pumpSheet(tester);

    // 初始只显示视口内的行（有备注时只显示备注名），底部模型需要滚动
    expect(find.text('Alpha Model'), findsOneWidget);
    expect(find.text('model-00'), findsNothing);
    expect(find.text('model-13'), findsNothing);
    await tester.drag(
      find.byType(CustomScrollView),
      const Offset(0, -400),
    );
    await tester.pumpAndSettle();
    expect(find.text('model-13'), findsOneWidget);
    await tester.drag(
      find.byType(CustomScrollView),
      const Offset(0, 400),
    );
    await tester.pumpAndSettle();

    // 全部测试并发执行：同时有多个探测在飞，受并发上限约束
    await tester.tap(find.text('全部测试'));
    await tester.pump();
    expect(settings.maxInFlight, 6);
    expect(loadingCount(tester), 6);
    expect(find.byIcon(Icons.schedule), findsWidgets);

    // 释放一个探测，队列自动补位下一个
    settings.completers['model-00']!.complete('ok');
    await tester.pump();
    expect(settings.completers.length, 7);
    expect(settings.inFlight, 6);
    expect(loadingCount(tester), 6);

    // 一个失败、其余全部成功（补位的新探测逐轮放行直到清空）
    settings.completers['model-01']!.completeError(Exception('boom'));
    await tester.pump();
    // 列表行内不显示报错文字，且并发未全部结束前不提前弹窗
    expect(find.text('boom'), findsNothing);
    expect(find.byType(MeoTalkDialog), findsNothing);
    while (settings.completers.values.any((c) => !c.isCompleted)) {
      for (final completer in settings.completers.values) {
        if (!completer.isCompleted) completer.complete('ok');
      }
      await tester.pump();
    }
    await tester.pumpAndSettle();
    // 全部结束后弹出报错弹窗，展示完整错误
    expect(find.byType(MeoTalkDialog), findsOneWidget);
    expect(find.text('测试失败'), findsOneWidget);
    expect(find.text('boom'), findsOneWidget);
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();

    expect(find.byType(MeoTalkDialog), findsNothing);
    expect(find.text('boom'), findsNothing);
    expect(find.byIcon(Icons.check_circle), findsWidgets);
    expect(find.byIcon(Icons.cancel), findsOneWidget);
    expect(find.text('查看报错 (1)'), findsOneWidget);
    expect(
      find.text('已测 14/14 · 成功 13 · 失败 1\n绘图、语音模型会真实生成一次，可能计费'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('multiple failed models merge into a single error dialog', (
    tester,
  ) async {
    String? copiedText;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    final settings = await pumpSheet(tester);
    await tester.tap(find.text('全部测试'));
    await tester.pump();

    settings.completers['model-00']!.completeError(
      Exception('HTTP 401: Invalid API key'),
    );
    settings.completers['model-02']!.completeError(
      Exception('HTTP 401: Invalid API key'),
    );
    settings.completers['model-03']!.completeError(
      Exception('Request timeout after 30s'),
    );
    await tester.pump();

    // 尚有其他模型在跑，不提前弹窗，列表内也不展示报错文本
    expect(find.byType(MeoTalkDialog), findsNothing);
    expect(find.textContaining('HTTP 401'), findsNothing);

    while (settings.completers.values.any((c) => !c.isCompleted)) {
      for (final completer in settings.completers.values) {
        if (!completer.isCompleted) completer.complete('ok');
      }
      await tester.pump();
    }
    await tester.pumpAndSettle();

    // 合并到同一个弹窗展示，相同报错归为一组
    expect(find.byType(MeoTalkDialog), findsOneWidget);
    expect(find.text('测试失败 (3)'), findsOneWidget);
    expect(find.text('Alpha Model、model-02'), findsOneWidget);
    expect(find.text('HTTP 401: Invalid API key'), findsOneWidget);
    expect(find.text('Request timeout after 30s'), findsOneWidget);

    // 复制全部报错且不关闭弹窗
    await tester.tap(find.text('复制'));
    await tester.pump();
    expect(copiedText, contains('Alpha Model、model-02'));
    expect(copiedText, contains('HTTP 401: Invalid API key'));
    expect(copiedText, contains('model-03'));
    expect(copiedText, contains('Request timeout after 30s'));
    expect(find.byType(MeoTalkDialog), findsOneWidget);

    // 关闭弹窗后，列表里依然只有模型名，点底部「查看报错 (3)」可重开
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    expect(find.byType(MeoTalkDialog), findsNothing);
    expect(find.textContaining('HTTP 401'), findsNothing);
    expect(find.text('查看报错 (3)'), findsOneWidget);

    await tester.tap(find.text('查看报错 (3)'));
    await tester.pumpAndSettle();
    expect(find.byType(MeoTalkDialog), findsOneWidget);
    expect(find.text('测试失败 (3)'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('model test sheet search filters and row tap retests', (
    tester,
  ) async {
    final settings = await pumpSheet(tester);

    // 搜索同时匹配模型 ID 与显示名
    await tester.enterText(find.byType(TextField), 'alpha');
    await tester.pumpAndSettle();
    expect(find.text('Alpha Model'), findsOneWidget);
    expect(find.text('model-01'), findsNothing);
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();

    // 点单行只测该模型
    await tester.tap(find.text('model-01'));
    await tester.pump();
    expect(settings.completers.keys, ['model-01']);
    settings.completers['model-01']!.complete('ok');
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.ancestor(
          of: find.text('model-01'),
          matching: find.byType(MoeSettingsRow),
        ),
        matching: find.byIcon(Icons.check_circle),
      ),
      findsOneWidget,
    );

    // 出结果后再点同一行触发重测
    await tester.tap(find.text('model-01'));
    await tester.pump();
    expect(settings.completers['model-01']!.isCompleted, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('speech recognition model is marked unsupported, not failed', (
    tester,
  ) async {
    final settings = await pumpSheet(
      tester,
      data: _testSettings.copyWith(
        modelTypes: const <String, String>{'provider_a:model-01': 'stt'},
      ),
    );

    await tester.tap(find.text('model-01'));
    await tester.pumpAndSettle();
    expect(settings.completers, isEmpty);
    expect(find.byIcon(Icons.remove_circle_outline), findsOneWidget);
    expect(find.byIcon(Icons.cancel), findsNothing);
    expect(find.textContaining('已测 0/14'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final dark in [false, true]) {
    testWidgets('model test sheet source rendered preview dark=$dark', (
      tester,
    ) async {
      if (!const bool.fromEnvironment('WRITE_MODEL_TEST_PREVIEW')) return;
      final capture = GlobalKey();
      final settings = await pumpSheet(
        tester,
        dark: dark,
        capture: capture,
        data: _testSettings.copyWith(
          modelTypes: const <String, String>{'provider_a:model-04': 'stt'},
        ),
      );

      // 制造混合状态：成功 + 失败 + 暂不支持 + 探测中 + 排队中
      await tester.tap(find.text('全部测试'));
      await tester.pump();
      settings.completers['model-00']!.complete('ok');
      settings.completers['model-02']!.complete('ok');
      settings.completers['model-03']!.completeError(
        Exception('HTTP 401: Invalid API key, please check your token'),
      );
      await tester.pump();
      await tester.pump();

      Future<void> writeCapture(String name) async {
        await tester.runAsync(() async {
          final boundary =
              capture.currentContext!.findRenderObject()
                  as RenderRepaintBoundary;
          final image = await boundary.toImage(pixelRatio: 1.5);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          final file = File('../../.codex-temp/model-test-sheet/$name.png');
          await file.parent.create(recursive: true);
          await file.writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }

      // 1. 模型列表预览（仅显示模型名与状态，底部带「查看报错」按钮）
      await writeCapture(dark ? 'dark' : 'light');

      // 2. 全部跑完并触发多模型合并报错弹窗预览
      settings.completers['model-01']!.completeError(
        Exception('HTTP 401: Invalid API key, please check your token'),
      );
      settings.completers['model-05']!.completeError(
        Exception('HTTP 429: Rate limit exceeded, retry after 60 seconds'),
      );
      await tester.pump();
      while (settings.completers.values.any((c) => !c.isCompleted)) {
        for (final completer in settings.completers.values) {
          if (!completer.isCompleted) completer.complete('ok');
        }
        await tester.pump();
      }
      await tester.pumpAndSettle();
      await writeCapture(dark ? 'error-dialog-dark' : 'error-dialog-light');
    });
  }
}
