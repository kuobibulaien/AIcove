import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aicove_flutter/src/core/database/database.dart';
import 'package:aicove_flutter/src/core/database/repositories/repositories.dart';
import 'package:aicove_flutter/src/features/agent_context/data/silly_tavern_preset_store.dart';
import 'package:aicove_flutter/src/features/agent_context/domain/preset_script_runtime.dart';
import 'package:aicove_flutter/src/features/agent_context/domain/silly_tavern_preset_parser.dart';
import 'package:aicove_flutter/src/features/agent_context/infrastructure/quickjs_preset_runtime.dart';
import 'package:aicove_flutter/src/features/assistant/application/assistant_preset_tools.dart';
import 'package:aicove_flutter/src/features/backup/data/conversation_exporter.dart';
import 'package:aicove_flutter/src/features/backup/data/conversation_importer.dart';
import 'package:aicove_flutter/src/features/backup/models/export_format.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;

String _buildPresetJson({
  required String name,
  required int bodyLength,
  int flatOrderCount = 0,
  Map<String, dynamic>? extensions,
}) {
  final prompts = <Map<String, dynamic>>[
    {
      'identifier': 'main',
      'name': '主提示词',
      'role': 'system',
      'content': 'A' * bodyLength,
      'system_prompt': true,
    },
    {'identifier': 'charDescription', 'name': '角色定义', 'marker': true},
    {'identifier': 'chatHistory', 'name': '聊天记录', 'marker': true},
  ];
  final order = <Map<String, dynamic>>[
    {'identifier': 'main', 'enabled': true},
    {'identifier': 'charDescription', 'enabled': true},
    {'identifier': 'chatHistory', 'enabled': true},
  ];
  if (flatOrderCount > 3) {
    for (var i = 0; i < flatOrderCount - 3; i++) {
      final id = 'extra_$i';
      prompts.add({
        'identifier': id,
        'name': '扩展 $i',
        'role': 'system',
        'content': 'x',
      });
      order.add({'identifier': id, 'enabled': false});
    }
  }
  return jsonEncode({
    'name': name,
    'prompts': prompts,
    'prompt_order': flatOrderCount > 0
        ? order
        : [
            {'character_id': 100001, 'order': order},
          ],
    if (extensions != null) 'extensions': extensions,
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('大预设导入上限与后台解析', () {
    test('流式解码在超过上限时立即中止，不会消费后续数据', () async {
      var emittedChunks = 0;
      Stream<List<int>> stream() async* {
        for (var i = 0; i < 10; i++) {
          emittedChunks++;
          yield List<int>.filled(64, 97);
        }
      }

      await expectLater(
        SillyTavernPresetParser.decodeBoundedByteStream(
          stream(),
          maxBytes: 128,
          tooLargeMessage: '自定义超限提示',
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            '自定义超限提示',
          ),
        ),
      );
      expect(emittedChunks, 3);
    });

    test('支持大于 2 MiB 与大于 16 MiB 的酒馆预设导入、重读与扁平 150 节点 prompt_order', () async {
      final tempDir = await Directory.systemTemp.createTemp('large-preset-');
      addTearDown(() => tempDir.delete(recursive: true));
      final store = SillyTavernPresetStore(
        documentsDirectoryResolver: () async => tempDir,
      );

      // 18 MiB 预设 + 150 个扁平 prompt_order 节点
      final largeSource = _buildPresetJson(
        name: '超大预设18M',
        bodyLength: 18 * 1024 * 1024,
        flatOrderCount: 150,
      );
      final bytes = utf8.encode(largeSource);
      expect(bytes.length, greaterThan(18 * 1024 * 1024));

      final decoded = await SillyTavernPresetParser.decodeBoundedByteStream(
        Stream<List<int>>.value(bytes),
      );
      final preview = await store.previewSourceAsync(
        decoded,
        sourceFileName: 'large_18m.json',
      );
      expect(preview.name, '超大预设18M');
      expect(preview.selectedOrder.entries.length, 150);

      final saved = await store.importParsedPreset(preview);
      final reloaded = await store.get(saved.id);
      expect(reloaded, isNotNull);
      expect(reloaded!.name, '超大预设18M');
      expect(reloaded.promptsById['main']?.content.length, 18 * 1024 * 1024);
    });

    test('AIcove 酱流式下载支持大于 2 MiB 的酒馆预设', () async {
      final source = _buildPresetJson(
        name: '三兆预设',
        bodyLength: 3 * 1024 * 1024,
      );
      final bytes = utf8.encode(source);
      final client = MockClient.streaming((request, _) async {
        return http.StreamedResponse(
          Stream<List<int>>.fromIterable([
            bytes.sublist(0, 1024 * 1024),
            bytes.sublist(1024 * 1024),
          ]),
          200,
          contentLength: bytes.length,
        );
      });

      final downloaded = await downloadAssistantText(
        'https://example.com/preset.json',
        client: client,
      );
      expect(downloaded.length, source.length);
      expect(kAssistantImportBytes, SillyTavernPresetParser.maxSourceBytes);
    });
  });

  group('预设脚本传参瘦身与 QuickJS 大预设兼容', () {
    test('spresetInput 仅携带轻量字段，extensions 去重并在 transport.js 中完整还原', () async {
      final enabledScript = {
        'id': 'script-enabled-1',
        'name': 'inspect_preset',
        'enabled': true,
        'content': r'''
          eventOn('CHAT_COMPLETION_PROMPT_READY', () => {
            const p = TavernHelper.getPreset();
            const hasSpreset = Boolean(p.extensions && p.extensions.SPreset && p.extensions.SPreset.tag === 'ok');
            const scriptCount = p.extensions?.tavern_helper?.scripts?.length || 0;
            TavernHelper.injectPrompts([{
              id: 'probe',
              role: 'system',
              content: 'spreset=' + hasSpreset + ',scripts=' + scriptCount,
              position: 'in_chat',
              depth: 0,
            }]);
          });
        ''',
      };
      final disabledHugeScript = {
        'id': 'script-disabled-huge',
        'name': 'disabled_blob',
        'enabled': false,
        'content': '//${'Z' * (2 * 1024 * 1024)}',
      };
      final source = _buildPresetJson(
        name: '脚本瘦身测试',
        bodyLength: 1024,
        extensions: {
          'SPreset': {'tag': 'ok'},
          'tavern_helper': {
            'variables': {'k': 'v'},
            'scripts': [enabledScript, disabledHugeScript],
          },
        },
      );
      final preset = const SillyTavernPresetParser().parseSource(
        source,
        sourceFileName: 'script.json',
        regexAuthorized: true,
      );
      final snapshot = PresetScriptSnapshot.fromPreset(
        preset,
        macros: const {'user': '用户', 'char': '角色'},
        toolsAllowed: true,
      )!;

      // transportInput 应剥离禁用巨型脚本与重复字段；rawJson 保持原契约完整
      final transport = snapshot.transportInput;
      expect(jsonEncode(transport).length, lessThan(200 * 1024));
      expect((transport['extensions'] as Map).containsKey('SPreset'), isFalse);
      expect(
        ((transport['extensions'] as Map)['tavern_helper'] as Map).containsKey(
          'scripts',
        ),
        isFalse,
      );
      expect(
        ((transport['extensions'] as Map)['tavern_helper'] as Map)['variables'],
        {'k': 'v'},
      );
      expect(snapshot.spresetInput.keys.toSet(), {
        'config',
        'macros',
        'activeIds',
      });

      final runtime = await QuickJsPresetRuntime.open(snapshot);
      try {
        final prepared = await runtime.prepare([
          {'role': 'user', 'content': 'hello'},
        ]);
        expect(
          prepared.any(
            (m) =>
                (m['content']?.toString() ?? '').contains(
                  'spreset=true,scripts=1',
                ),
          ),
          isTrue,
        );
      } finally {
        await runtime.close();
      }
    });

    test('大于 17 MiB 的无脚本酒馆预设可顺利打开 QuickJS 运行时', () async {
      final source = _buildPresetJson(
        name: '17M无脚本预设',
        bodyLength: 17 * 1024 * 1024,
      );
      final preset = const SillyTavernPresetParser().parseSource(
        source,
        sourceFileName: 'huge.json',
      );
      final snapshot = PresetScriptSnapshot.fromPreset(
        preset,
        macros: const {'user': 'U', 'char': 'C'},
        toolsAllowed: true,
      )!;

      final runtime = await QuickJsPresetRuntime.open(snapshot);
      try {
        final prepared = await runtime.prepare([
          {'role': 'user', 'content': 'ping'},
        ]);
        expect(prepared.last['content'], 'ping');
      } finally {
        await runtime.close();
      }
    });
  });

  group('离线角色备份携带并恢复酒馆预设正文', () {
    test('导出绑定 3 MiB 预设的角色后，新设备导入能完整恢复预设且不覆盖已有完好预设', () async {
      final root = await Directory.systemTemp.createTemp('backup-preset-');
      addTearDown(() => root.delete(recursive: true));

      final sourceDocs = await Directory(p.join(root.path, 'src_docs')).create();
      final sourceTmp = await Directory(p.join(root.path, 'src_tmp')).create();
      final outDir = await Directory(p.join(root.path, 'out')).create();
      final dstDocs = await Directory(p.join(root.path, 'dst_docs')).create();
      final dstTmp = await Directory(p.join(root.path, 'dst_tmp')).create();

      final sourceStore = SillyTavernPresetStore(
        documentsDirectoryResolver: () async => sourceDocs,
      );
      final importedPreset = await sourceStore.importSource(
        _buildPresetJson(name: '备份大预设3M', bodyLength: 3 * 1024 * 1024),
        sourceFileName: 'backup_3m.json',
      );

      final srcDb = AppDatabase.forTesting(NativeDatabase.memory());
      final dstDb = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(() async {
        await srcDb.close();
        await dstDb.close();
      });

      await srcDb.into(srcDb.conversations).insert(
        ConversationsCompanion.insert(
          id: 'conv_preset_1',
          title: '带预设角色',
          displayName: '带预设角色',
          recipeId: Value(importedPreset.id),
          createdAt: 1000,
          updatedAt: 1000,
        ),
      );

      final exporter = ConversationExporter(
        convRepo: ConversationRepository(srcDb),
        msgRepo: MessageRepository(srcDb),
        blockRepo: MessageBlockRepository(srcDb),
        temporaryDirectoryResolver: () async => sourceTmp,
        documentsDirectoryResolver: () async => sourceDocs,
        presetDataDirectoryResolver: () async => sourceDocs,
        outputDirectoryResolver: () async => outDir,
        appVersionResolver: () async => '0.5.6',
      );

      final exported = await exporter.exportConversations(
        conversationIds: const ['conv_preset_1'],
        options: const ExportOptions(
          scopes: [
            SyncScope.characterCards,
            SyncScope.characterSettings,
            SyncScope.chatHistory,
          ],
        ),
      );

      // 在全新目标设备上导入
      final importer = ConversationImporter(
        convRepo: ConversationRepository(dstDb),
        msgRepo: MessageRepository(dstDb),
        blockRepo: MessageBlockRepository(dstDb),
        temporaryDirectoryResolver: () async => dstTmp,
        documentsDirectoryResolver: () async => dstDocs,
      );

      final importResult = await importer.import(
        file: File(exported.filePath),
        selectedScopes: const [
          SyncScope.characterCards,
          SyncScope.characterSettings,
          SyncScope.chatHistory,
        ],
        selectedConversationIds: const ['conv_preset_1'],
      );
      expect(importResult.conversationIds, ['conv_preset_1']);

      final dstConv = await ConversationRepository(
        dstDb,
      ).getById('conv_preset_1');
      expect(dstConv?.recipeId, importedPreset.id);

      final dstStore = SillyTavernPresetStore(
        documentsDirectoryResolver: () async => dstDocs,
      );
      final restored = await dstStore.get(importedPreset.id);
      expect(restored, isNotNull);
      expect(restored!.name, '备份大预设3M');
      expect(restored.promptsById['main']?.content.length, 3 * 1024 * 1024);

      // 目标设备修改了本地预设名称后，再次导入备份（新建副本）不应覆盖已有完好预设
      await dstStore.renamePreset(importedPreset.id, '本机自定义名称');
      await importer.import(
        file: File(exported.filePath),
        selectedScopes: const [
          SyncScope.characterCards,
          SyncScope.characterSettings,
          SyncScope.chatHistory,
        ],
        selectedConversationIds: const ['conv_preset_1'],
        conflictResolutions: const {
          'conv_preset_1': ImportConflictResolution.createNew,
        },
      );
      final stillLocal = await dstStore.get(importedPreset.id);
      expect(stillLocal?.name, '本机自定义名称');
    });
  });
}
