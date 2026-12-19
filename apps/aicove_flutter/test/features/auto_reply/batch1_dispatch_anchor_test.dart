import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:aicove_flutter/src/features/auto_reply/data/background_message_reprocessor.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:aicove_flutter/src/core/database/database.dart' as db;
import 'package:aicove_flutter/src/core/database/database_provider.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_dispatch_service.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_trigger.dart';
import 'package:aicove_flutter/src/features/chat/conversation_providers.dart';
import 'package:aicove_flutter/src/features/chat/domain/conversation.dart';
import 'package:aicove_flutter/src/features/chat/domain/message.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_send_service.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_tts_handler.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_types.dart';
import 'package:aicove_flutter/src/core/models/message_block.dart';
import 'package:aicove_flutter/src/features/chat/services/conversation_short_window_store.dart';
import 'package:aicove_flutter/src/features/plugins/domain/plugin.dart';
import 'package:aicove_flutter/src/features/settings/app_settings.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _convId = 'batch1_dispatch';

class _Conversations extends ConversationsNotifier {
  @override
  Future<List<Conversation>> build() async => [
    Conversation(
      id: _convId,
      title: 'Role',
      displayName: 'Role',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    ),
  ];
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

class _Settings extends AppSettingsNotifier {
  @override
  Future<AppSettings> build() async => mapUiModelsToAppSettings({});
}

class _Send extends ChatSendService {
  _Send(super.ref);

  @override
  Future<ApiCallResult> processAssistantReplyWithPlugins({
    required Conversation conv,
    required String rawReplyText,
  }) async => ApiCallResult(
    rawReplyText: rawReplyText,
    replyText: rawReplyText,
    processedText: 'reply',
    pluginEvents: const [],
    toolResults: const [],
  );
}

class _Delivery implements ChatTtsHandler {
  _Delivery(this.run);
  final Future<List<Message>> Function(Message raw) run;

  @override
  Future<List<Message>> prepareBackgroundSnapshot({
    required String convId,
    required Message rawMessage,
    required AssistantMessageBuildResult buildResult,
    required String replyText,
    required List<PluginEvent> pluginEvents,
    required bool ttsEnabled,
    bool fallbackFailedMedia = false,
  }) => run(rawMessage);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final paths = PathProviderPlatform.instance;
  late Directory root;
  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('dispatch_anchor');
    PathProviderPlatform.instance = _Paths(root.path);
  });
  tearDownAll(() async {
    PathProviderPlatform.instance = paths;
    await root.delete(recursive: true);
  });
  for (final deletedWhilePreparing in [false, true]) {
    test('dispatch waits for full media without publishing pending blocks '
        '(conversation deleted: $deletedWhilePreparing)', () async {
      SharedPreferences.setMockInitialValues({});
      final database = db.AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(database.close);
      final now = DateTime.now();
      await database
          .into(database.conversations)
          .insert(
            db.ConversationsCompanion.insert(
              id: _convId,
              title: 'Role',
              displayName: 'Role',
              createdAt: now.millisecondsSinceEpoch,
              updatedAt: now.millisecondsSinceEpoch,
            ),
          );
      var attempts = 0;
      final entered = Completer<Message>();
      final release = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          conversationsProvider.overrideWith(_Conversations.new),
          appSettingsProvider.overrideWith(_Settings.new),
          chatSendServiceProvider.overrideWith(_Send.new),
          chatTtsHandlerProvider.overrideWithValue(
            _Delivery((raw) async {
              attempts++;
              if (!entered.isCompleted) entered.complete(raw);
              await release.future;
              return [
                Message.text(
                  id: 'text',
                  role: 'assistant',
                  content: 'reply',
                  createdAt: raw.createdAt,
                ),
                Message.fromBlocks(
                  id: 'voice',
                  role: 'assistant',
                  createdAt: raw.createdAt,
                  blocks: [
                    AudioBlock(
                      messageId: 'voice',
                      url: 'voice.wav',
                      text: '早安',
                    ),
                  ],
                ),
                Message.fromBlocks(
                  id: 'sticker',
                  role: 'assistant',
                  createdAt: raw.createdAt,
                  blocks: [
                    EmojiBlock(
                      messageId: 'sticker',
                      emojiId: 'happy',
                      path: 'happy.png',
                      matchedTag: '开心',
                    ),
                  ],
                ),
                Message.fromBlocks(
                  id: '${raw.id}_image',
                  role: 'assistant',
                  sourceMessageId: raw.id,
                  blocks: [
                    ImageBlock(
                      messageId: '${raw.id}_image',
                      url: 'https://example.invalid/generated.png',
                    ),
                  ],
                  createdAt: raw.createdAt,
                ),
              ];
            }),
          ),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await container.read(conversationsProvider.future);
      final cache = container.read(conversationTimelineCacheProvider);
      await cache.loadCachedMessages(_convId);
      var finished = false;
      final sending = container
          .read(autoReplyDispatchServiceProvider)
          .dispatchTestTrigger(
            AutoReplyTrigger(
              id: 'trigger',
              title: 'check in',
              type: AutoReplyTriggerType.delay,
              status: AutoReplyTriggerStatus.prepared,
              createdAt: now,
              nextFireAt: now,
              allowNight: true,
              requireExact: false,
              delayMinutes: 1,
              manual: false,
              conversationId: _convId,
              cachedContent:
                  'reply<tts>早安</tts><sticker tag="开心"/><image>月亮</image>',
              preparedAt: now,
            ),
          )
          .whenComplete(() => finished = true);
      final raw = await entered.future.timeout(const Duration(seconds: 5));
      expect(raw.id, startsWith('bg_test_'));
      expect(finished, isFalse);
      final prefs = await SharedPreferences.getInstance();
      final key = 'local.bg_pending_delivery.${raw.id}';
      expect(await database.select(database.messages).get(), isEmpty);
      expect(
        await database.select(database.messageProjectionMappings).get(),
        isEmpty,
      );
      expect(
        (await database.select(database.conversations).getSingle()).unreadCount,
        0,
      );
      expect(
        cache.peekWindow(conversationId: _convId, limit: 10)!.messages,
        isEmpty,
      );
      final draft = jsonDecode(prefs.getString(key)!);
      expect(draft['rawText'], contains('<tts>早安</tts>'));
      expect(draft['rawPayload']['proactive'], true);
      await container
          .read(backgroundMessageReprocessorProvider)
          .reprocessRecentBackgroundMessages();
      expect(attempts, 1);
      if (deletedWhilePreparing) {
        await database
            .update(database.conversations)
            .write(
              db.ConversationsCompanion(
                deletedAt: Value(now.millisecondsSinceEpoch),
              ),
            );
      }
      release.complete();
      expect((await sending).success, !deletedWhilePreparing);
      expect(prefs.containsKey(key), false);
      if (deletedWhilePreparing) {
        expect(await database.select(database.messages).get(), isEmpty);
        expect(
          cache.peekWindow(conversationId: _convId, limit: 10)!.messages,
          isEmpty,
        );
      } else {
        final after = await database.select(database.messages).getSingle();
        expect(after.id, raw.id);
        expect(after.createdAt, raw.createdAt.millisecondsSinceEpoch);
        expect(
          (await database.select(database.conversations).getSingle())
              .unreadCount,
          1,
        );
        expect(
          await database.select(database.messageProjectionMappings).get(),
          hasLength(4),
        );
        expect(
          cache
              .peekWindow(conversationId: _convId, limit: 10)!
              .messages
              .first
              .displayText,
          'reply',
        );
        expect(after.rawPayload, contains('"bg_reprocessed":true'));
        final blocks = cache
            .peekWindow(conversationId: _convId, limit: 10)!
            .messages
            .expand((m) => m.blocks ?? <MessageBlock>[]);
        expect(blocks.whereType<AudioBlock>().single.url, 'voice.wav');
        expect(blocks.whereType<EmojiBlock>().single.path, 'happy.png');
        expect(
          blocks.whereType<ImageBlock>().single.url,
          'https://example.invalid/generated.png',
        );
      }
    });
  }
}
