// F group (batch 2 plan §5): the WorkManager task delivers a proactive
// message exactly once, also when a previous run was killed after writing
// the message but before marking the trigger fired.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aicove_flutter/src/features/auto_reply/data/incoming_call_notification.dart';

import 'package:aicove_flutter/src/features/chat/domain/message.dart' as model;
import 'package:aicove_flutter/src/features/chat/services/chat_frontend_message_projection_service.dart';

import 'package:aicove_flutter/src/core/database/database.dart' hide Conversation, MessageBlock;
import 'package:aicove_flutter/src/core/media/media_store.dart';
import 'package:aicove_flutter/src/core/sync/cloud_setting_policy.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_claim_store.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/background_service.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/conversation_proactive_state.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/conversation_proactive_state_storage.dart';
import 'package:aicove_flutter/src/core/api/request_control.dart';
import 'package:aicove_flutter/src/core/database/database_provider.dart';
import 'package:aicove_flutter/src/core/models/block_status.dart';
import 'package:aicove_flutter/src/core/models/block_type.dart';
import 'package:aicove_flutter/src/core/models/message_block.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/background_message_reprocessor.dart';
import 'package:aicove_flutter/src/features/chat/domain/conversation.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_send_service.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_tts_handler.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_types.dart';
import 'package:aicove_flutter/src/features/plugins/domain/plugin.dart';
import 'package:aicove_flutter/src/features/plugins/plugin_providers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// Test-only platform fake; production uses the direct path_provider dependency.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => path;
}

class _MediaPreparation implements ChatTtsHandler {
  _MediaPreparation(this.prepare);
  final Future<List<model.Message>> Function(model.Message, List<PluginEvent>) prepare;

  @override
  Future<List<model.Message>> prepareBackgroundSnapshot({
    required String convId,
    required model.Message rawMessage,
    required AssistantMessageBuildResult buildResult,
    required String replyText,
    required List<PluginEvent> pluginEvents,
    required bool ttsEnabled,
    bool fallbackFailedMedia = false,
  }) => prepare(rawMessage, pluginEvents);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CheckColdPlugins extends ChatSendService {
  _CheckColdPlugins(this.ref) : super(ref);
  final Ref ref;

  @override
  Future<ApiCallResult> processAssistantReplyWithPlugins({
    required Conversation conv,
    required String rawReplyText,
  }) {
    final manager = ref.read(pluginManagerProvider);
    expect(manager.getPlugin('image')!.getConfig()['selectedProviderId'],
        'saved-image-provider');
    expect(ref.read(stickerPluginConfigProvider).systemPromptTemplate,
        'Saved sticker instructions: {tags}');
    expect(manager.getPlugin('tts')!.getConfig()['voiceFrequency'], 17);
    expect(conv.enabledPlugins, ['image', 'sticker']);
    return super.processAssistantReplyWithPlugins(conv: conv, rawReplyText: rawReplyText);
  }
}

const _triggerKey = 'aicove.auto_triggers.v1';
const _conv = 'conv_bg';
const _trigger = 't_bg';

Map<String, Object?> _triggerJson() => {
      'id': _trigger,
      'title': '早安',
      'type': 'custom',
      'status': 'pending',
      'created_at': DateTime.now().toIso8601String(),
      'next_fire_at': DateTime.now().toIso8601String(),
      'allow_night': true,
      'prompt': '问候一下',
      'cached_content': '早上好呀',
      'prepared_at': DateTime.now().toIso8601String(),
      'conversation_id': _conv,
    };

/// A connection closed a moment ago may still hold the file in drift's
/// background isolate; retry the helper's own open on a lock.
Future<T> _withDb<T>(Future<T> Function(AppDatabase db) body) async {
  for (var attempt = 0;; attempt++) {
    final db = AppDatabase();
    try {
      return await body(db);
    } catch (e) {
      final locked = '$e'.contains('(code 5)') || '$e'.contains('(code 6)');
      if (!locked || attempt >= 6) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 50 * (1 << attempt)));
    } finally {
      await db.close();
    }
  }
}

Future<List<Message>> _messages() => _withDb(
      (db) => (db.select(db.messages)
            ..where((m) => m.conversationId.equals(_conv)))
          .get(),
    );

Future<int> _unread() => _withDb((db) async =>
    (await (db.select(db.conversations)..where((c) => c.id.equals(_conv)))
            .getSingle())
        .unreadCount);

Future<String?> _status() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final list = jsonDecode(prefs.getString(_triggerKey)!) as List;
  return (list.single as Map)['status'] as String?;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();


  for (final (reply, expected) in [
    ('<sticker tag="开心"/>', '[表情：开心]'),
    ('<sticker/>', '[表情]'),
    ('<emoji tag="开心"/>', '[表情：开心]'),
    ('<tts>早安</tts><sticker tag="开心"/>', '早安'),
  ]) {
    test('background display is readable for $reply', () {
      final payload = buildBackgroundAssistantStoragePayload(reply);
      expect(payload.displayText, expected);
      expect(payload.rawPayload['displayReplyText'], expected);
    });
    test('background raw payload is visible before enrichment for $reply', () {
      final payload = buildBackgroundAssistantStoragePayload(reply);
      final projected = const ChatFrontendMessageProjectionService().projectMessage(
        model.Message(
          id: 'bg_sticker', role: 'assistant', content: reply,
          createdAt: DateTime(2026), rawPayload: payload.rawPayload,
        ),
      );
      expect(projected, hasLength(1));
      expect(projected.single.role, 'assistant');
      expect(projected.single.displayText, expected);
    });
  }


  test('active reply payload accepts only a nonempty trimmed conversation id', () {
    expect(activeReplyConversationIdOf('active_reply: conv_target '), 'conv_target');
    for (final payload in [null, '', 'active_reply:', 'active_reply:  ',
      'incoming_call:conv_target', 'other:conv_target']) {
      expect(activeReplyConversationIdOf(payload), isNull);
    }
  });

  test('active reply notification ids are stable and separate from call ids', () {
    expect(activeReplyNotificationId('trigger'), activeReplyNotificationId('trigger'));
    expect(activeReplyNotificationId('trigger'),
        0x20000000 | ('trigger'.hashCode & 0x0FFFFFFF));
    expect(activeReplyNotificationId('trigger'), isNot(incomingCallNotificationId('trigger')));
  });

  late Directory root;
  late PathProviderPlatform oldPaths;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('bg_delivery_');
    oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    SharedPreferences.setMockInitialValues({
      _triggerKey: jsonEncode([_triggerJson()]),
    });
    final now = DateTime.now().millisecondsSinceEpoch;
    await _withDb(
      (db) => db.into(db.conversations).insert(ConversationsCompanion.insert(
            id: _conv,
            title: '理',
            displayName: '理',
            createdAt: now,
            updatedAt: now,
          )),
    );
  });

  tearDown(() async {
    PathProviderPlatform.instance = oldPaths;
    await root.delete(recursive: true);
  });

  Map<String, dynamic> task() => {
        'triggerId': _trigger,
        'convId': _conv,
        'prompt': '问候一下',
        'characterName': '理',
      };

  for (final worker in [true, false]) {
    test('crashed private draft resumes past the fire window, worker=$worker', () async {
      final prefs = await SharedPreferences.getInstance();
      final old = DateTime.now().subtract(const Duration(hours: 3));
      final id = backgroundTriggerMessageId(_trigger);
      const body = '准备好了<tts>早上好</tts>';
      final payload = buildBackgroundAssistantStoragePayload(body);
      final key = 'local.bg_pending_delivery.$id';
      await prefs.setString(_triggerKey, jsonEncode([
        {..._triggerJson(), 'next_fire_at': old.toIso8601String(), 'manual': false},
      ]));
      final draft = jsonEncode({
        'messageId': id, 'conversationId': _conv, 'triggerId': _trigger,
        'createdAt': old.millisecondsSinceEpoch, 'rawText': body,
        'displayText': payload.displayText,
        'rawPayload': {...payload.rawPayload, 'bg_origin_device_id': await MediaStore.localDeviceId},
      });
      await prefs.setString(key, draft);
      await prefs.setInt('local.bg_reprocess.attempts.$id', 1);
      await _withDb((database) async {
        final claims = AutoReplyClaimStore(database);
        final token = (await claims.tryClaim(triggerId: _trigger, claimedBy: 'worker', now: old))!;
        await claims.beginDelivery(_trigger, token, messageId: id, now: old);
        await claims.tryClaimMedia(id, now: old);
      });
      var preparations = 0;
      final overrides = [
        chatTtsHandlerProvider.overrideWithValue(_MediaPreparation((raw, events) async {
          preparations++;
          expect(await _messages(), isEmpty);
          expect(raw.rawPayload!['rawReplyText'], body);
          return [model.Message.fromBlocks(
            id: 'audio', role: 'assistant', createdAt: raw.createdAt,
            blocks: [AudioBlock(messageId: 'audio', url: 'restored.wav', text: '早上好')],
          )];
        })),
      ];
      if (worker) {
        await runActiveReplyTaskForTest(task(),
          generate: (_) => fail('Draft recovery must not generate another reply'),
          mediaOverrides: overrides,
        );
        expect(await _status(), 'fired');
      } else {
        await _withDb((database) async {
          final providers = ProviderContainer(overrides: [
            databaseProvider.overrideWithValue(database), ...overrides,
          ]);
          try {
            await providers.read(backgroundMessageReprocessorProvider).reprocessRecentBackgroundMessages();
          } finally {
            providers.dispose();
          }
        });
      }
      expect(preparations, 1);
      expect(prefs.containsKey(key), false);
      expect(prefs.getInt('local.bg_reprocess.attempts.$id'), 2);
      final row = (await _messages()).single;
      expect(row.createdAt, old.millisecondsSinceEpoch);
      expect(row.rawPayload, contains('restored.wav'));
      expect(jsonDecode(row.rawPayload!)['bg_reprocessed'], true);
      expect(await _unread(), 1);
      // A kill between COMMIT and preference cleanup must not deliver twice.
      await prefs.setString(key, draft);
      await _withDb((database) async {
        final providers = ProviderContainer(overrides: [
          databaseProvider.overrideWithValue(database), ...overrides,
        ]);
        try {
          await providers.read(backgroundMessageReprocessorProvider).recoverPendingDeliveries();
        } finally {
          providers.dispose();
        }
      });
      expect(await _unread(), 1);
      expect(preparations, 1);
      expect(prefs.containsKey(key), false);
    });
  }

  test('WorkManager uses the short notification for a failed image-only reply', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const channel = MethodChannel('dexterous.com/flutter/local_notifications');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final bodies = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'show') bodies.add((call.arguments as Map)['body'] as String);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_triggerKey, jsonEncode([
      {..._triggerJson(), 'cached_content': '<image>private scene</image>'},
    ]));
    await runActiveReplyTaskForTest(task(), mediaOverrides: [
      chatTtsHandlerProvider.overrideWithValue(_MediaPreparation(
        (_, _) async => throw StateError('preparation failed'),
      )),
    ]);
    expect(bodies, ['[图片]']);
    expect((await _messages()).single.content, '[图片]');
  });

  for (final timesOut in [false, true]) {
    test('WorkManager notifies after media preparation (timeout: $timesOut)', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      const channel = MethodChannel('dexterous.com/flutter/local_notifications');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final notifications = <MethodCall>[];
      final preparations = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'show') {
          notifications.add(call);
          preparations.add('notified');
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      const reply = '早安<image>月亮</image><emoji tag="开心"/><tts>抱抱</tts>';
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_triggerKey, jsonEncode([
        {..._triggerJson(), 'cached_content': reply},
      ]));
      await prefs.setString('aicove.plugins.image.config',
          jsonEncode({'selectedProviderId': 'saved-image-provider'}));
      await prefs.setString('aicove.plugins.sticker.config',
          jsonEncode({'systemPromptTemplate': 'Saved sticker instructions: {tags}'}));
      await prefs.setString('aicove.plugins.tts.config', jsonEncode({'voiceFrequency': 17}));

      await _withDb((database) => database.customStatement(
        'UPDATE conversations SET enabled_plugins = ? WHERE id = ?',
        [jsonEncode(['image', 'sticker']), _conv],
      ));
      final entered = Completer<void>();
      late Future<void> requestScopeClosed;
      final id = backgroundTriggerMessageId(_trigger);
      final attemptKey = 'local.bg_reprocess.attempts.$id';
      final picture = await File(p.join(root.path, 'generated.png'))
          .writeAsBytes([1, 2, 3]);
      final handler = _MediaPreparation((raw, events) async {
        expect(await _messages(), isEmpty);
        expect(await _unread(), 0);
        expect(prefs.containsKey('local.bg_pending_delivery.$id'), true);
        expect(events.any((event) => event.type == 'image_generate'), true);
        expect(events.any((event) => event.type == 'tts_convert'), false);
        expect(notifications, isEmpty);
        expect(prefs.getInt(attemptKey), 1);
        requestScopeClosed = RequestControl.cancellation!.whenCancelled;
        entered.complete();
        if (timesOut) {
          await requestScopeClosed;
          RequestControl.cancellation!.throwIfCancelled();
        }
        preparations.add('prepared');
        final sticker = events.singleWhere((event) => event.type == 'sticker_convert');
        return [
          model.Message.text(
            id: '${raw.id}_text', role: 'assistant', content: '补齐后的摘要',
            createdAt: raw.createdAt,
          ),
          for (final (index, block) in <MessageBlock>[
            ImageBlock(messageId: raw.id, localPath: picture.path),
            EmojiBlock(messageId: raw.id, emojiId: sticker.data['stickerId'] as String,
                path: sticker.data['assetPath'] as String, matchedTag: '开心'),
            AudioBlock(messageId: raw.id, url: 'https://example.invalid/audio',
                text: '抱抱'),
          ].indexed)
            model.Message.fromBlocks(
              id: '${raw.id}_media_$index',
              role: 'assistant',
              sourceMessageId: raw.id,
              blocks: [block],
              createdAt: raw.createdAt,
            ),
        ];
      });
      final running = runActiveReplyTaskForTest(
        task(),
        mediaTimeout: timesOut
            ? const Duration(milliseconds: 500)
            : const Duration(seconds: 10),
        mediaOverrides: [
          chatSendServiceProvider.overrideWith(_CheckColdPlugins.new),
          chatTtsHandlerProvider.overrideWithValue(handler),
        ],
      );
      await entered.future.timeout(const Duration(seconds: 5));
      await running;
      await requestScopeClosed.timeout(const Duration(seconds: 1));
      final row = (await _messages()).single;
      final payload = jsonDecode(row.rawPayload!) as Map<String, dynamic>;
      expect(payload['bg_origin_device_id'], await MediaStore.localDeviceId);
      expect(payload['bg_reprocessed'], !timesOut);
      expect(prefs.containsKey('local.bg_pending_delivery.$id'), false);
      expect(preparations, [if (!timesOut) 'prepared', 'notified']);
      expect((notifications.single.arguments as Map)['body'], timesOut
          ? buildBackgroundAssistantStoragePayload(reply).displayText
          : '补齐后的摘要');
      expect(await _status(), 'fired');
      expect(await _unread(), 1);
      expect(row.content, isNot(contains('月亮')));
      expect(payload['rawReplyText'], reply);
      expect(payload['displayReplyText'], isNot(contains('月亮')));
      expect(payload['processedText'], isNot(contains('月亮')));
      if (timesOut) {
        final projected = const ChatFrontendMessageProjectionService()
            .projectMessage(model.Message(
              id: row.id, role: 'assistant', content: row.content,
              createdAt: DateTime.fromMillisecondsSinceEpoch(row.createdAt),
              rawPayload: payload,
            ));
        final image = projected.expand((m) => m.images).single;
        expect(image.status, BlockStatus.error);
        expect(image.prompt, '月亮');
        expect(projected.map((m) => m.displayText).join(), isNot(contains('月亮')));
      }
      if (!timesOut) {
        final blocks = const ChatFrontendMessageProjectionService()
            .projectMessage(model.Message(
              id: row.id, role: 'assistant', content: row.content,
              createdAt: DateTime.fromMillisecondsSinceEpoch(row.createdAt),
              rawPayload: payload,
            ))
            .expand((m) => m.blocks ?? <MessageBlock>[]);
        expect(blocks.map((b) => b.type), containsAll([
          BlockType.image, BlockType.emoji, BlockType.audio,
        ]));
        expect(blocks.any((b) => b.status == BlockStatus.pending), isFalse);
      } else {
        await _withDb((database) async {
          final foreground = ProviderContainer(overrides: [
            databaseProvider.overrideWithValue(database),
            chatTtsHandlerProvider.overrideWithValue(_MediaPreparation(
              (raw, _) async => [model.Message.text(
                id: '${raw.id}_fallback', role: 'assistant',
                content: '前台已补齐', createdAt: raw.createdAt,
              )],
            )),
          ]);
          try {
            await foreground.read(backgroundMessageReprocessorProvider)
                .reprocessRecentBackgroundMessages();
            final fixed = await foreground.read(messageRepositoryProvider).getById(id);
            expect(jsonDecode(fixed!.rawPayload!)['bg_reprocessed'], true);
            expect(fixed.createdAt, row.createdAt);
            expect(prefs.getInt(attemptKey), 2);
          } finally {
            foreground.dispose();
          }
        });
      }
    });
  }

  test('background delivery retains the earliest active automatic plan', () async {
    final prefs = await SharedPreferences.getInstance();
    Map<String, Object?> planned(String id, int minutes, {
      String source = 'aiScheduler', String status = 'pending', String conv = _conv,
    }) => {..._triggerJson(), 'id': id, 'source': source, 'status': status,
      'conversation_id': conv,
      'next_fire_at': DateTime.now().add(Duration(minutes: minutes)).toIso8601String()};
    await prefs.setString(_triggerKey, jsonEncode([
      {..._triggerJson(), 'source': 'aiScheduler'},
      planned('later', 20), planned('first', 10),
      planned('manual', 1, source: 'userManual'),
      planned('finished', 2, status: 'fired'),
      planned('elsewhere', 3, conv: 'other'),
    ]));
    final storage = ConversationProactiveStateStorage();
    await storage.saveStates({_conv: const ConversationProactiveState(
      conversationId: _conv, pendingAutoTriggerId: _trigger,
    )});
    await runActiveReplyTaskForTest(task());
    final state = (await storage.loadStates())[_conv]!;
    expect(state.pendingAutoTriggerId, 'first');
    expect(state.mode, ConversationProactiveMode.active);
    expect(state.unrepliedCount, 0);
  });

  test('delivers once under a stable id, then marks fired and completes',
      () async {
    await runActiveReplyTaskForTest(task());

    final messages = await _messages();
    expect(messages.single.id, backgroundTriggerMessageId(_trigger));
    expect(messages.single.content, '早上好呀');
    expect(jsonDecode(messages.single.rawPayload!)['bg_origin_device_id'],
        await MediaStore.localDeviceId);
    expect(await _unread(), 1);
    expect(await _status(), 'fired');
    final prefs = await SharedPreferences.getInstance();
    final clock = cloudPreferenceTimes(
      prefs, _triggerKey, prefs.getString(_triggerKey), 'test-device',
    );
    expect(clock['value'], isNotNull, reason: '后台终态必须携带同步设置时间戳');
    final logs = await Directory(
      '${root.path}/logs',
    ).list().where((f) => f is File).toList();
    final diagnosticText = await (logs.single as File).readAsString();
    final records = diagnosticText
        .trim()
        .split('\n')
        .map((line) => jsonDecode(line) as Map);
    final completed =
        records.singleWhere(
              (r) => r['metadata']?['event'] == 'task_completed',
            )['metadata']
            as Map;
    expect(completed['category'], 'backgroundDelivery');
    expect(completed['entityId'], backgroundTriggerMessageId(_trigger));
    expect(completed['elapsedMs'], isNonNegative);
    expect(diagnosticText, isNot(contains('早上好呀')));
    // The completed claim keeps a late foreground attempt out for good.
    expect(
      await _withDb((db) => AutoReplyClaimStore(db).tryClaim(
            triggerId: _trigger,
            claimedBy: AutoReplyClaimOwner.foreground,
            now: DateTime.now().add(const Duration(hours: 2)),
          )),
      isNull,
    );
  });

  test('a database locked while the task opens it is reopened, not reused',
      () async {
    // Another connection holds the file exclusively, so the task's first
    // open fails reading the schema version. Drift keeps that failure on the
    // connection for good: the retry has to open a new one.
    late AppDatabase holder;
    for (var attempt = 0;; attempt++) {
      holder = AppDatabase.forTesting(NativeDatabase(
        File(p.join(root.path, 'aicove.db')),
        setup: (db) => db.execute('PRAGMA locking_mode = EXCLUSIVE'),
      ));
      try {
        await holder.customStatement('BEGIN EXCLUSIVE');
        break;
      } catch (e) {
        await holder.close();
        if (!'$e'.contains('(code 5)') || attempt >= 6) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 50 * (1 << attempt)));
      }
    }
    final released = Future<void>.delayed(
      const Duration(milliseconds: 300),
      () async {
        await holder.customStatement('COMMIT');
        await holder.close();
      },
    );

    await runActiveReplyTaskForTest(task());
    await released;

    expect((await _messages()).single.content, '早上好呀');
    expect(await _status(), 'fired');
  });

  test('a locked read of the role model is retried, not treated as unset',
      () async {
    // Global model A has no key; the role picked B, which has one. A lock
    // while reading the role's model must not fall back to A.
    Map<String, Object?> provider(String id, List<String> keys) => {
          'id': id,
          'apiKeys': keys,
          'apiBaseUrl': 'http://127.0.0.1:9/v1',
          'enabled': true,
          'models': ['m-$id'],
          'visible_models': ['m-$id'],
          'custom_config': {'requestFormat': 'openai'},
        };
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'aicove.ui_models.v1',
      jsonEncode({
        'providers': [provider('a', []), provider('b', ['sk-b'])],
        'visible_models': ['a:m-a', 'b:m-b'],
        'default_model': 'a:m-a',
        'default_chat_models': ['a:m-a'],
      }),
    );
    await _withDb((db) => db.customStatement(
          "UPDATE conversations SET session_provider = 'b:m-b' "
          "WHERE id = '$_conv'",
        ));
    late AppDatabase holder;
    for (var attempt = 0;; attempt++) {
      holder = AppDatabase.forTesting(NativeDatabase(
        File(p.join(root.path, 'aicove.db')),
        setup: (db) => db.execute('PRAGMA locking_mode = EXCLUSIVE'),
      ));
      try {
        await holder.customStatement('BEGIN EXCLUSIVE');
        break;
      } catch (e) {
        await holder.close();
        if (!'$e'.contains('(code 5)') || attempt >= 6) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 50 * (1 << attempt)));
      }
    }
    final released = Future<void>.delayed(
      const Duration(milliseconds: 300),
      () async {
        await holder.customStatement('COMMIT');
        await holder.close();
      },
    );

    await runActiveReplyTaskForTest(task());
    await released;

    await prefs.reload();
    final logs = jsonDecode(prefs.getString('aicove.auto_trigger_logs.v1')!)
        as List;
    final started = logs.cast<Map>().singleWhere(
          (log) => log['event'] == 'task_started',
        );
    expect((started['metadata'] as Map)['model'], 'b:m-b');
  });

  test('a run killed after writing is finished without a second message',
      () async {
    // Previous run: claimed, began delivery, wrote the message (with its
    // summary and unread count, in one transaction), died before marking
    // fired.
    final killedAt = DateTime.now().subtract(const Duration(minutes: 30));
    await _withDb((db) async {
      final store = AutoReplyClaimStore(db);
      final token = await store.tryClaim(
        triggerId: _trigger,
        claimedBy: AutoReplyClaimOwner.background,
        now: killedAt,
      );
      await store.beginDelivery(_trigger, token!, now: killedAt);
      await db.into(db.messages).insert(MessagesCompanion.insert(
            id: backgroundTriggerMessageId(_trigger),
            conversationId: _conv,
            role: 'assistant',
            content: '早上好呀',
            createdAt: killedAt.millisecondsSinceEpoch,
          ));
      await db.customStatement(
        "UPDATE conversations SET unread_count = 1 WHERE id = '$_conv'",
      );
    });

    await runActiveReplyTaskForTest(task());

    expect(await _messages(), hasLength(1));
    expect(await _unread(), 1);
    expect(await _status(), 'fired');
    expect(
      await _withDb((db) => AutoReplyClaimStore(db).stateOf(_trigger)),
      isA<AutoReplyClaimDelivered>(),
    );
  });

  test('a run killed after beginning delivery but before writing is not '
      'retried and ends as interrupted', () async {
    final killedAt = DateTime.now().subtract(const Duration(minutes: 30));
    await _withDb((db) async {
      final store = AutoReplyClaimStore(db);
      final token = await store.tryClaim(
        triggerId: _trigger,
        claimedBy: AutoReplyClaimOwner.background,
        now: killedAt,
      );
      await store.beginDelivery(_trigger, token!, now: killedAt);
    });

    await runActiveReplyTaskForTest(task());

    expect(await _messages(), isEmpty);
    expect(await _status(), 'expired');
  });

  test('an interrupted foreground delivery is recognised by the message id '
      'it recorded', () async {
    final killedAt = DateTime.now().subtract(const Duration(minutes: 30));
    await _withDb((db) async {
      final store = AutoReplyClaimStore(db);
      final token = await store.tryClaim(
        triggerId: _trigger,
        claimedBy: AutoReplyClaimOwner.foreground,
        now: killedAt,
      );
      await store.beginDelivery(_trigger, token!,
          messageId: 'msg_fg', now: killedAt);
      await db.into(db.messages).insert(MessagesCompanion.insert(
            id: 'msg_fg',
            conversationId: _conv,
            role: 'assistant',
            content: '早上好呀',
            createdAt: killedAt.millisecondsSinceEpoch,
          ));
    });

    await runActiveReplyTaskForTest(task());

    expect(await _messages(), hasLength(1));
    expect(await _status(), 'fired');
  });

  test('a delivery still inside its lease is left to its holder', () async {
    await _withDb((db) async {
      final store = AutoReplyClaimStore(db);
      final token = await store.tryClaim(
        triggerId: _trigger,
        claimedBy: AutoReplyClaimOwner.foreground,
      );
      await store.beginDelivery(_trigger, token!, messageId: 'msg_fg');
    });

    // The holder may still be writing: nothing is written or finalised here.
    // The task reschedules a check past the delivery lease; without
    // WorkManager in tests that fails and propagates, so the run is not
    // counted as done.
    await expectLater(runActiveReplyTaskForTest(task()), throwsA(anything));
    expect(await _messages(), isEmpty);
    expect(await _status(), 'pending');
  });

  test('a claim inside its lease is left alone and the task does not end '
      'as done', () async {
    await _withDb((db) => AutoReplyClaimStore(db).tryClaim(
          triggerId: _trigger,
          claimedBy: AutoReplyClaimOwner.foreground,
        ));

    // The task reschedules past the lease; without WorkManager in tests
    // that fails, and the failure propagates so WorkManager would retry
    // instead of counting the run as done.
    await expectLater(runActiveReplyTaskForTest(task()), throwsA(anything));

    expect(await _messages(), isEmpty);
    expect(await _status(), 'pending');
  });

  test('the other side having begun delivery means nothing is written here',
      () async {
    // A taken-over holder is refused at beginDelivery (lease test); here the
    // other side's delivery has started before this task claims.
    await _withDb((db) async {
      final store = AutoReplyClaimStore(db);
      final token = await store.tryClaim(
        triggerId: _trigger,
        claimedBy: AutoReplyClaimOwner.foreground,
      );
      await store.beginDelivery(_trigger, token!);
    });

    await expectLater(runActiveReplyTaskForTest(task()), throwsA(anything));

    expect(await _messages(), isEmpty);
  });
}
