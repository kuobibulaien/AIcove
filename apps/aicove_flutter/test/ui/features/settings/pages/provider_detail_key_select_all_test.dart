import 'dart:convert';

import 'package:aicove_flutter/src/ui/features/settings/pages/provider_detail_page.dart';
import 'package:aicove_flutter/src/ui/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const oldKey = 'sk-fish-old-key-0123456789abcdefghijklmnopqrstuvwxyz';

  testWidgets('tapping the API key field selects the whole key', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({
      'aicove.ui_models.v1': jsonEncode({
        'providers': [
          {
            'id': 'relay',
            'displayName': 'Relay',
            'apiKeys': [oldKey],
            'apiBaseUrl': 'https://relay.example.com/v1',
            'enabled': true,
            'models': ['m1'],
            'visible_models': ['m1'],
            'hidden_models': <String>[],
            'capabilities': ['chat'],
            'custom_config': <String, dynamic>{},
          },
        ],
      }),
    });
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData(extensions: [MoeColors.light()]),
          home: const Scaffold(body: ProviderDetailPage(providerId: 'relay')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final keyField = find.byWidgetPredicate(
      (w) => w is TextField && w.controller?.text == oldKey,
    );
    expect(keyField, findsOneWidget);
    // 点在中间：没有全选时光标会落在这里，粘贴就会把新旧密钥拼在一起。
    await tester.tapAt(tester.getCenter(keyField));
    await tester.pumpAndSettle();

    final controller = tester.widget<TextField>(keyField).controller!;
    expect(controller.selection.start, 0);
    expect(controller.selection.end, oldKey.length);
    expect(tester.takeException(), isNull);
  });
}
