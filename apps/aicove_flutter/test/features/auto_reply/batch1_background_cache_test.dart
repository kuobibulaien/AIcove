import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aicove_flutter/src/core/database/database.dart' as db;
import 'package:aicove_flutter/src/core/database/database_provider.dart';
import 'package:aicove_flutter/src/core/models/message_block.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_claim_store.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/background_message_reprocessor.dart';
import 'package:aicove_flutter/src/features/chat/conversation_timeline_providers.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_message_projection_codec.dart';
import 'package:aicove_flutter/src/features/chat/services/conversation_short_window_store.dart';
import 'package:aicove_flutter/src/features/chat/domain/message.dart' as model;
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late db.AppDatabase foreground;
  late db.AppDatabase background;
  late ProviderContainer container;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final directory = await Directory.systemTemp.createTemp('bg_cache_');
    final file = File('${directory.path}/aicove.sqlite');
    // These are distinct executors against one file, like the app's isolates.
    final wasWarningDisabled =
        driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    try {
      foreground = db.AppDatabase.forTesting(NativeDatabase(file));
      background = db.AppDatabase.forTesting(NativeDatabase(file));
    } finally {
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = wasWarningDisabled;
    }
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(foreground),
        backgroundReprocessDeviceIdProvider.overrideWith((_) async => 'local'),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await background.close();
      await foreground.close();
      await directory.delete(recursive: true);
    });
  });

  test(
    'separate engines cannot spend concurrently or release a successor lease',
    () async {
      final first = AutoReplyClaimStore(background);
      final second = AutoReplyClaimStore(foreground);
      final now = DateTime.now();
      const id = 'bg_trigger_exclusive';
      final key = AutoReplyClaimStore.mediaKey(id);
      final old = (await first.tryClaimMedia(id, now: now))!;
      expect(
        await second.tryClaimMedia(
          id,
          now: now.add(const Duration(seconds: 129)),
        ),
        isNull,
      );
      final later = now.add(const Duration(seconds: 131));
      final current = (await second.tryClaimMedia(id, now: later))!;
      await first.release(key, old);
      expect(await second.isCurrent(key, current), true);
      await second.release(key, current);
      expect(await first.tryClaimMedia(id, now: later), isNotNull);
    },
  );

  for (final processed in [false, true]) {
    test(
      'cross-connection cache updates same-type media, reprocessed=$processed',
      () async {
        final now = DateTime.now().millisecondsSinceEpoch;
        await foreground
            .into(foreground.conversations)
            .insert(
              db.ConversationsCompanion.insert(
                id: 'c',
                title: 'c',
                displayName: 'c',
                createdAt: now,
                updatedAt: now,
              ),
            );
        final createdAt = DateTime.fromMillisecondsSinceEpoch(now);
        String payload(String url) => jsonEncode(
          ChatMessageProjectionCodec.copyWithProjectedMessages(
            {'bg_reprocessed': processed},
            [
              model.Message(
                id: 'bg_media__proj_0',
                role: 'assistant',
                content: '',
                createdAt: createdAt,
                blocks: [
                  AudioBlock(
                    id: 'audio',
                    messageId: 'bg_media__proj_0',
                    url: url,
                    createdAt: createdAt,
                  ),
                  EmojiBlock(
                    id: 'sticker',
                    messageId: 'bg_media__proj_0',
                    emojiId: 'wave',
                    path: '$url.png',
                    createdAt: createdAt,
                  ),
                  ImageBlock(
                    id: 'image',
                    messageId: 'bg_media__proj_0',
                    url: 'https://example.invalid/$url.jpg',
                    createdAt: createdAt,
                  ),
                ],
              ),
            ],
          ),
        );
        await foreground
            .into(foreground.messages)
            .insert(
              db.MessagesCompanion.insert(
                id: 'bg_media',
                conversationId: 'c',
                role: 'assistant',
                content: '',
                createdAt: now,
                rawPayload: Value(payload('old.wav')),
              ),
            );
        final cache = container.read(conversationTimelineCacheProvider);
        Future<String> audioUrl() async =>
            (await cache.loadCachedMessages('c')).single.audios.single.url;
        expect(await audioUrl(), 'old.wav');

        await (background.update(background.messages)
              ..where((table) => table.id.equals('bg_media')))
            .write(db.MessagesCompanion(rawPayload: Value(payload('new.wav'))));
        expect(await audioUrl(), 'old.wav');

        if (processed) {
          await container
              .read(backgroundMessageReprocessorProvider)
              .reprocessRecentBackgroundMessages();
        } else {
          final provider = conversationMessageWindowProvider('c');
          final subscription = container.listen(provider, (_, _) {});
          addTearDown(subscription.close);
          final opened = await container.read(provider.future);
          expect(opened.messages.single.audios.single.url, 'new.wav');
        }
        expect(await audioUrl(), 'new.wav');
        final blocks = (await cache.loadCachedMessages('c')).single.blocks!;
        expect(blocks.whereType<EmojiBlock>().single.path, 'new.wav.png');
        expect(
          blocks.whereType<ImageBlock>().single.url,
          'https://example.invalid/new.wav.jpg',
        );
      },
    );
  }

  for (final processed in [false, true]) {
    test(
      'warm cache includes plain bg raw even when reprocessed=$processed',
      () async {
        final now = DateTime.now().millisecondsSinceEpoch;
        for (final conv in ['c1', 'c2']) {
          await foreground
              .into(foreground.conversations)
              .insert(
                db.ConversationsCompanion.insert(
                  id: conv,
                  title: conv,
                  displayName: conv,
                  createdAt: now,
                  updatedAt: now,
                ),
              );
        }
        final cache = container.read(conversationTimelineCacheProvider);
        for (final conv in ['c1', 'c2']) {
          expect(await cache.loadCachedMessages(conv), isEmpty);
          await background
              .into(background.messages)
              .insert(
                db.MessagesCompanion.insert(
                  id: 'bg_$conv',
                  conversationId: conv,
                  role: 'assistant',
                  content: '后台文字',
                  createdAt: now,
                  rawPayload: Value(
                    jsonEncode({
                      'rawReplyText': '后台文字',
                      'bg_origin_device_id': 'local',
                      'bg_reprocessed': processed,
                    }),
                  ),
                ),
              );
          expect(await cache.loadCachedMessages(conv), isEmpty);
          await cache.replaceMessagesTransient(
            conversationId: conv,
            messages: [
              model.Message(
                id: 'draft_$conv',
                sourceMessageId: 'inflight_$conv',
                role: 'assistant',
                content: 'still streaming',
                createdAt: DateTime.now(),
              ),
            ],
          );
        }
        await container
            .read(backgroundMessageReprocessorProvider)
            .reprocessRecentBackgroundMessages();
        for (final conv in ['c1', 'c2']) {
          expect(
            (await cache.loadCachedMessages(
              conv,
            )).map((m) => m.sourceMessageId ?? m.id),
            contains('bg_$conv'),
          );
          expect(
            (await cache.loadCachedMessages(conv)).map((m) => m.id),
            contains('draft_$conv'),
          );
        }
      },
    );
  }

  test(
    'sweep invalidates foreground drift watchers after isolate writes',
    () async {
      final changes = StreamIterator(
        foreground.select(foreground.messages).watch(),
      );
      try {
        final now = DateTime.now().millisecondsSinceEpoch;
        await foreground
            .into(foreground.conversations)
            .insert(
              db.ConversationsCompanion.insert(
                id: 'c',
                title: 'c',
                displayName: 'c',
                createdAt: now,
                updatedAt: now,
              ),
            );
        expect(await changes.moveNext(), isTrue);
        expect(changes.current, isEmpty);
        await background
            .into(background.messages)
            .insert(
              db.MessagesCompanion.insert(
                id: 'bg_external',
                conversationId: 'c',
                role: 'assistant',
                content: '后台',
                createdAt: now,
              ),
            );
        await container
            .read(backgroundMessageReprocessorProvider)
            .reprocessRecentBackgroundMessages();
        expect(
          await changes.moveNext().timeout(const Duration(seconds: 5)),
          isTrue,
        );
        expect(changes.current.map((row) => row.id), contains('bg_external'));
      } finally {
        await changes.cancel();
      }
    },
  );
}
