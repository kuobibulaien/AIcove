import 'dart:async';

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
  for (final deletedWhilePreparing in [false, true]) {
    test('dispatch waits for full media without publishing pending blocks '
        '(anchor deleted: $deletedWhilePreparing)', () async {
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
              entered.complete(raw);
              await release.future;
              return [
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
              cachedContent: 'reply<image>月亮</image>',
              preparedAt: now,
            ),
          )
          .whenComplete(() => finished = true);
      final raw = await entered.future.timeout(const Duration(seconds: 5));
      expect(raw.id, startsWith('bg_test_'));
      expect(finished, isFalse);
      final before = await database.select(database.messages).getSingle();
      expect(before.id, raw.id);
      expect(
        cache
            .peekWindow(conversationId: _convId, limit: 10)!
            .messages
            .single
            .displayText,
        'reply',
      );
      expect(await database.select(database.messageBlocks).get(), isEmpty);
      if (deletedWhilePreparing) {
        await (database.update(
          database.messages,
        )..where((m) => m.id.equals(raw.id))).write(
          db.MessagesCompanion(deletedAt: Value(now.millisecondsSinceEpoch)),
        );
      }
      release.complete();
      expect((await sending).success, isTrue);
      final after = await database.select(database.messages).getSingle();
      expect(after.id, before.id);
      expect(after.createdAt, before.createdAt);
      if (deletedWhilePreparing) {
        expect(after.rawPayload, before.rawPayload);
        expect(after.deletedAt, isNotNull);
      } else {
        expect(after.rawPayload, contains('"bg_reprocessed":true'));
        final blocks = cache
            .peekWindow(conversationId: _convId, limit: 10)!
            .messages
            .expand((m) => m.blocks ?? <MessageBlock>[]);
        expect(
          blocks.whereType<ImageBlock>().single.url,
          'https://example.invalid/generated.png',
        );
      }
    });
  }
}
