import 'dart:convert';
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:aicove_flutter/src/core/database/database.dart' as db;
import 'package:aicove_flutter/src/core/database/database_provider.dart';
import 'package:aicove_flutter/src/features/sync/data/cloud_local_store.dart';
import 'package:aicove_flutter/src/core/database/repositories/message_projection_mapping_repository.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/background_message_reprocessor.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_claim_store.dart';
import 'package:aicove_flutter/src/features/chat/conversation_providers.dart';
import 'package:aicove_flutter/src/features/chat/domain/conversation.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_send_service.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_frontend_message_projection_service.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_history_store.dart';
import 'package:aicove_flutter/src/features/plugins/domain/plugin.dart';
import 'package:aicove_flutter/src/features/plugins/plugin_providers.dart';
import 'package:aicove_flutter/src/features/settings/app_settings.dart';
import 'package:aicove_flutter/src/features/plugins/tts/tts_player_manager.dart';
import 'package:aicove_flutter/src/features/plugins/tts/voice_request.dart';
import 'package:aicove_flutter/src/features/chat/services/conversation_short_window_store.dart';
import 'package:aicove_flutter/src/features/chat/domain/message.dart' as model;
import 'package:aicove_flutter/src/features/chat/chat_providers.dart';

const _id = 'bg_trigger_test';
const _body = '正文<tts>抱抱你</tts>晚饭吃了吗';

class _Settings extends AppSettingsNotifier {
  _Settings(this.tts);
  final bool tts;
  @override
  Future<AppSettings> build() async =>
      mapUiModelsToAppSettings({}).copyWith(ttsEnabled: tts);
}

class _Conversations extends ConversationsNotifier {
  @override
  Future<List<Conversation>> build() async => [
    Conversation(
      id: 'c',
      title: 'c',
      displayName: 'c',
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    ),
  ];
}

class _Send extends ChatSendService {
  _Send(super.ref);
  int calls = 0;
  bool fail = false;
  bool image = false;
  bool emptyProjection = false;
  Future<void> Function()? duringProcessing;
  @override
  Future<ApiCallResult> processAssistantReplyWithPlugins({
    required Conversation conv,
    required String rawReplyText,
  }) async {
    calls++;
    if (fail) throw StateError('plugin failed');
    await duringProcessing?.call();
    return ApiCallResult(
      rawReplyText: rawReplyText,
      replyText: rawReplyText,
      processedText: emptyProjection ? '' : '正文晚饭吃了吗',
      pluginEvents: [
        if (!emptyProjection) ...[
          if (image)
            PluginEvent(
              pluginId: 'image',
              type: 'image_generate',
              data: {'prompt': '月亮'},
            ),
          PluginEvent(
            pluginId: 'tts',
            type: 'tts_convert',
            data: {'text': '抱抱你'},
          ),
        ],
      ],
      toolResults: [],
    );
  }
}

class _Mappings extends MessageProjectionMappingRepository {
  _Mappings(super.db);
  bool fail = false;
  @override
  Future<void> replaceForRawMessage({
    required String rawMessageId,
    required List<db.MessageProjectionMappingsCompanion> mappings,
  }) async {
    if (fail) throw StateError('delivery failed');
    return super.replaceForRawMessage(
      rawMessageId: rawMessageId,
      mappings: mappings,
    );
  }
}

class _OfflineTts extends TtsPlayerManager {
  _OfflineTts() : super(() => null);
  final events = StreamController<TtsPlayItem>.broadcast();
  final entered = Completer<void>();
  late PluginEvent event;
  bool autoComplete = false;
  @override
  Stream<TtsPlayItem> get processedStream => events.stream;
  @override
  Future<void> addEvents(List<PluginEvent> incoming) async {
    event = incoming.single;
    if (!entered.isCompleted) entered.complete();
    if (autoComplete) scheduleMicrotask(complete);
  }

  void complete() => events.add(
    TtsPlayItem(
      id: event.id,
      text: '抱抱你',
      event: event,
      audioUrl: 'https://example.invalid/audio.wav',
      status: TtsPlayItemStatus.completed,
    ),
  );
  @override
  void dispose() {
    unawaited(events.close());
    super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late db.AppDatabase database;
  late ProviderContainer container;
  late _Send send;
  late _Mappings mappings;
  late int at;
  _OfflineTts? manager;
  bool enableTts = false;
  setUp(() async {
    enableTts = false;
    SharedPreferences.setMockInitialValues({});
    database = db.AppDatabase.forTesting(NativeDatabase.memory());
    at = DateTime.now().millisecondsSinceEpoch - 60000;
    await database
        .into(database.conversations)
        .insert(
          db.ConversationsCompanion.insert(
            id: 'c',
            title: 'c',
            displayName: 'c',
            createdAt: at,
            updatedAt: at,
          ),
        );
    await database
        .into(database.messages)
        .insert(
          db.MessagesCompanion.insert(
            id: _id,
            conversationId: 'c',
            role: 'assistant',
            content: _body,
            createdAt: at,
            rawPayload: Value(
              jsonEncode({
                'version': 1,
                'bg_origin_device_id': 'phone',
                'rawReplyText': _body,
                'displayReplyText': _body,
              }),
            ),
          ),
        );
    mappings = _Mappings(database);
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        backgroundReprocessDeviceIdProvider.overrideWith((_) async => 'phone'),
        conversationsProvider.overrideWith(_Conversations.new),
        appSettingsProvider.overrideWith(() => _Settings(enableTts)),
        messageProjectionMappingRepositoryProvider.overrideWithValue(mappings),
        ttsPlayerManagerProvider.overrideWith((_) => manager),
        chatSendServiceProvider.overrideWith((ref) => send = _Send(ref)),
      ],
    );
  });
  tearDown(() async {
    container.dispose();
    await database.close();
  });
  Future<void> sweep() => container
      .read(backgroundMessageReprocessorProvider)
      .reprocessRecentBackgroundMessages();
  Future<List<model.Message>> projectCanonicalRaw() async {
    final raw =
        (await container.read(chatHistoryStoreProvider).loadAllRawMessages('c'))
            .single;
    expect(raw.id, _id);
    expect(raw.rawPayload!.containsKey('projectedMessages'), false);
    final projections = const ChatFrontendMessageProjectionService()
        .projectMessage(raw);
    expect(projections, isNotEmpty);
    for (final message in projections) {
      expect(message.sourceMessageId, _id);
      expect(message.createdAt.millisecondsSinceEpoch, at);
      for (final block in message.blocks ?? []) {
        expect(block.createdAt.millisecondsSinceEpoch, at);
      }
    }
    return projections;
  }


  Future<void> insertExternal(String id, {String content = '外部消息'}) =>
      database.customStatement(
        'INSERT INTO messages (id, conversation_id, role, content, created_at) '
        'VALUES (?, ?, ?, ?, ?)',
        [id, 'c', 'assistant', content, at],
      );

  void expectWarmContains(ConversationTimelineCache cache, String id) {
    expect(
      cache.peekWindow(conversationId: 'c', limit: 50)!.messages
          .any((m) => m.sourceMessageIdOrSelf == id),
      true,
    );
  }

  test('foreground sweep respects a fresh delivery claim, then takes over', () async {
    const triggerId = 'test';
    final claims = AutoReplyClaimStore(database);
    final now = DateTime.now();
    final token = (await claims.tryClaim(triggerId: triggerId, claimedBy: 'worker'))!;
    expect(await claims.beginDelivery(triggerId, token, messageId: _id), true);
    container.read(chatSendServiceProvider);
    await sweep();
    expect(send.calls, 0);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('local.bg_reprocess.attempts.$_id'), isNull);

    await database.customStatement(
      'UPDATE auto_reply_trigger_claims SET completed_at = ? WHERE trigger_id = ?',
      [now.subtract(const Duration(minutes: 11)).millisecondsSinceEpoch, triggerId],
    );
    await sweep();
    expect(send.calls, 1);
    final row = await database.select(database.messages).getSingle();
    expect(jsonDecode(row.rawPayload!)['bg_reprocessed'], true);
  });

  test('direct enrichment and a foreground sweep cannot process the same row', () async {
    container.read(chatSendServiceProvider);
    final entered = Completer<void>();
    final release = Completer<void>();
    send.duringProcessing = () async {
      entered.complete();
      await release.future;
    };
    final row = await database.select(database.messages).getSingle();
    final processing = container.read(backgroundMessageReprocessorProvider)
        .reprocessMessage(row, skipClaimGuard: true);
    await entered.future.timeout(const Duration(seconds: 5));
    await sweep();
    expect(send.calls, 1);
    release.complete();
    expect(await processing, true);
    expect(await container.read(backgroundMessageReprocessorProvider)
        .reprocessMessage(row, skipClaimGuard: true), false);
    expect(send.calls, 1);
  });

  test('a timed-out third attempt cannot publish late or spend a fourth attempt', () async {
    const key = 'local.bg_reprocess.attempts.$_id';
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(key, 2);
    final row = await database.select(database.messages).getSingle();
    container.read(chatSendServiceProvider);
    final entered = Completer<void>();
    final release = Completer<void>();
    send.duringProcessing = () async {
      entered.complete();
      await release.future;
    };
    final reprocessor = container.read(backgroundMessageReprocessorProvider);
    final timed = reprocessor.reprocessMessage(
      row, timeout: const Duration(milliseconds: 100), skipClaimGuard: true,
    );
    await entered.future.timeout(const Duration(seconds: 5));
    expect(await timed, false);
    expect(await database.select(database.messages).getSingle(), row);
    expect(prefs.getInt(key), 3);
    expect(await reprocessor.reprocessMessage(row, skipClaimGuard: true), false);
    release.complete();
    await Future<void>.delayed(Duration.zero);
    expect(await database.select(database.messages).getSingle(), row);

    expect(await reprocessor.reprocessMessage(row, skipClaimGuard: true), true);
    expect(send.calls, 1);
    expect(jsonDecode(
      (await database.select(database.messages).getSingle()).rawPayload!,
    )['bg_reprocessed'], true);
  });

  test('a warm window reloads an enriched anchor written by another container', () async {
    final cache = container.read(conversationTimelineCacheProvider);
    await cache.loadCachedMessages('c');
    final other = ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(database),
      backgroundReprocessDeviceIdProvider.overrideWith((_) async => 'phone'),
      conversationsProvider.overrideWith(_Conversations.new),
      appSettingsProvider.overrideWith(() => _Settings(false)),
      chatSendServiceProvider.overrideWith(_Send.new),
    ]);
    addTearDown(other.dispose);
    final row = await database.select(database.messages).getSingle();
    final before = cache.peekWindow(conversationId: 'c', limit: 20)!
        .messages.map((m) => m.displayText).join();
    expect(await other.read(backgroundMessageReprocessorProvider)
        .reprocessMessage(row, skipClaimGuard: true), true);
    await sweep();
    final after = cache.peekWindow(conversationId: 'c', limit: 20)!
        .messages.map((m) => m.displayText).join();
    expect(after, isNot(before));
    expect(after, '正文抱抱你晚饭吃了吗');
  });

  test('concurrent sweep reruns for a committed background arrival', () async {
    container.read(chatSendServiceProvider);
    final entered = Completer<void>();
    final release = Completer<void>();
    send.duringProcessing = () async {
      if (!entered.isCompleted) {
        entered.complete();
        await release.future;
      }
    };
    final first = sweep();
    await entered.future.timeout(const Duration(seconds: 3));
    final cache = container.read(conversationTimelineCacheProvider);
    await cache.loadCachedMessages('c');
    await insertExternal('bg_trigger_2', content: _body);
    await database.customStatement(
      'UPDATE messages SET raw_payload=? WHERE id=?',
      [jsonEncode({
        'version': 1, 'bg_origin_device_id': 'phone',
        'rawReplyText': _body, 'displayReplyText': _body,
      }), 'bg_trigger_2'],
    );
    final second = sweep();
    release.complete();
    await second;
    await first;
    final row = await (database.select(database.messages)
      ..where((t) => t.id.equals('bg_trigger_2'))).getSingle();
    expect(jsonDecode(row.rawPayload!)['bg_reprocessed'], true);
    expect((await cache.loadCachedMessages('c'))
        .any((m) => m.sourceMessageIdOrSelf == 'bg_trigger_2'), true);
    expectWarmContains(cache, 'bg_trigger_2');
  });

  test('external non-bg SQLite arrival refreshes warm cache and retains draft', () async {
    await database.customStatement('DELETE FROM messages');
    await insertExternal('raw_msg_1');
    final cache = container.read(conversationTimelineCacheProvider);
    await cache.loadCachedMessages('c');
    await cache.replaceMessagesTransient(
      conversationId: 'c',
      messages: [model.Message(
        id: 'draft', sourceMessageId: 'inflight', role: 'assistant',
        content: 'still streaming', createdAt: DateTime.now(),
      )],
    );
    await insertExternal('raw_msg_alarm_2');
    await sweep();
    final cached = await cache.loadCachedMessages('c');
    expect(cached.any((m) => m.sourceMessageIdOrSelf == 'raw_msg_alarm_2'), true);
    expect(cached.any((m) => m.id == 'draft'), true);
    expectWarmContains(cache, 'raw_msg_alarm_2');
    expectWarmContains(cache, 'inflight');
  });

  for (final (body, expected) in [
    ('<sticker tag="未知表情"/>', '[表情：未知表情]'),
    ('<sticker tag="  "/>', '[表情]'),
    ('<emoji tag="未知表情"/>', '[表情：未知表情]'),
    ('<tts> </tts>', '[消息]'),
  ]) {
    test('empty media projection commits visible fallback on its first sweep: $body', () async {
      await database.customStatement(
        'UPDATE messages SET content=?, raw_payload=? WHERE id=?',
        [body, jsonEncode({
          'version': 1, 'bg_origin_device_id': 'phone',
          'rawReplyText': body, 'displayReplyText': body == '<tts> </tts>' ? '' : body,
        }), _id],
      );
      container.read(chatSendServiceProvider);
      send.emptyProjection = true;
      final cache = container.read(conversationTimelineCacheProvider);
      await cache.loadCachedMessages('c');
      await expectLater(sweep(), completes);
      final row = await database.select(database.messages).getSingle();
      expect(jsonDecode(row.rawPayload!)['bg_reprocessed'], true);
      expect(send.calls, 1);
      final projections = await projectCanonicalRaw();
      expect(projections.single.displayText, expected);
      expect((await cache.loadCachedMessages('c')).single.displayText, expected);
      expect(cache.peekWindow(conversationId: 'c', limit: 20)!.messages.single.displayText,
          expected);
    });
  }

  test('unprocessed origin-device media older than 48 hours is still enriched', () async {
    final old = DateTime.now().subtract(const Duration(days: 4)).millisecondsSinceEpoch;
    await database.customStatement('UPDATE messages SET created_at=? WHERE id=?', [old, _id]);
    container.read(chatSendServiceProvider);
    await sweep();
    expect(send.calls, 1);
    final row = await database.select(database.messages).getSingle();
    expect(row.createdAt, old);
    expect(jsonDecode(row.rawPayload!)['bg_reprocessed'], true);
  });

  test('only the origin device enriches the same replicated bg row', () async {
    final replicaDb = db.AppDatabase.forTesting(NativeDatabase.memory());
    await replicaDb
        .into(replicaDb.conversations)
        .insert(
          (await database.select(database.conversations).getSingle())
              .toCompanion(false),
        );
    final original = await database.select(database.messages).getSingle();
    await replicaDb
        .into(replicaDb.messages)
        .insert(original.toCompanion(false));
    late _Send replicaSend;
    final replica = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(replicaDb),
        backgroundReprocessDeviceIdProvider.overrideWith((_) async => 'mac'),
        conversationsProvider.overrideWith(_Conversations.new),
        appSettingsProvider.overrideWith(() => _Settings(false)),
        chatSendServiceProvider.overrideWith((ref) => replicaSend = _Send(ref)),
      ],
    );
    try {
      replica.read(chatSendServiceProvider);
      await replica
          .read(backgroundMessageReprocessorProvider)
          .reprocessRecentBackgroundMessages();
      expect(replicaSend.calls, 0);
      expect(
        (await SharedPreferences.getInstance()).getKeys().where(
          (key) => key.startsWith('local.bg_reprocess.'),
        ),
        isEmpty,
      );
      expect(await replicaDb.select(replicaDb.messages).getSingle(), original);
      await sweep();
      expect(send.calls, 1);
      expect(
        jsonDecode(
          (await database.select(database.messages).getSingle()).rawPayload!,
        )['bg_reprocessed'],
        true,
      );
    } finally {
      replica.dispose();
      await replicaDb.close();
    }
  });

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.android,
    TargetPlatform.iOS,
  ]) {
    test('legacy bg ownership on $platform', () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final row = await database.select(database.messages).getSingle();
      final payload = jsonDecode(row.rawPayload!) as Map<String, dynamic>;
      payload.remove('bg_origin_device_id');
      await database.customStatement(
        'UPDATE messages SET raw_payload=? WHERE id=?',
        [jsonEncode(payload), _id],
      );
      container.read(chatSendServiceProvider);
      final before = await database.select(database.messages).getSingle();
      await sweep();
      if (platform == TargetPlatform.macOS) {
        expect(send.calls, 0);
        expect(await database.select(database.messages).getSingle(), before);
      } else {
        expect(send.calls, 1);
      }
    });
  }

  test(
    'three failures survive service recreation then commit readable fallback without more paid calls',
    () async {
      container.read(chatSendServiceProvider);
      send.fail = true;
      for (var attempt = 0; attempt < 3; attempt++) {
        await sweep();
        container.invalidate(backgroundMessageReprocessorProvider);
      }
      final localKeys = (await SharedPreferences.getInstance()).getKeys().where(
        (key) => key.startsWith('local.bg_reprocess.'),
      );
      expect(localKeys, isNotEmpty);
      expect(localKeys.any(CloudLocalStore.syncPreference), false);
      final row = await database.select(database.messages).getSingle();
      expect(jsonDecode(row.rawPayload!)['bg_reprocessed'], true);
      expect(row.deletedAt, isNull);
      expect(row.content, _body);
      final projections = await projectCanonicalRaw();
      expect(
        projections.map((message) => message.displayText).join(),
        '正文抱抱你晚饭吃了吗',
      );
      await sweep();
      expect(send.calls, 3);
    },
  );

  test(
    'spent budget retries failed snapshot commit with zero further plugin calls',
    () async {
      container.read(chatSendServiceProvider);
      send.fail = true;
      mappings.fail = true;
      for (var i = 0; i < 3; i++) {
        await sweep();
      }
      final original = await database.select(database.messages).getSingle();
      expect(original.deletedAt, isNull);
      expect(jsonDecode(original.rawPayload!)['bg_reprocessed'], isNot(true));
      mappings.fail = false;
      container.invalidate(backgroundMessageReprocessorProvider);
      await sweep();
      expect(send.calls, 3);
      expect(
        jsonDecode(
          (await database.select(database.messages).getSingle()).rawPayload!,
        )['bg_reprocessed'],
        true,
      );
    },
  );

  test(
    'third image failure falls back only that segment and retains prepared audio',
    () async {
      manager = _OfflineTts()..autoComplete = true;
      addTearDown(() {
        manager?.dispose();
        manager = null;
      });
      enableTts = true;
      const body = '前文<tts>抱抱你</tts><image>月亮</image>后文';
      final original = await database.select(database.messages).getSingle();
      final payload = jsonDecode(original.rawPayload!) as Map<String, dynamic>;
      payload['rawReplyText'] = body;
      payload['displayReplyText'] = body;
      await database.customStatement(
        'UPDATE messages SET content=?,raw_payload=? WHERE id=?',
        [body, jsonEncode(payload), _id],
      );
      container.read(chatSendServiceProvider);
      send.image = true;
      for (var i = 0; i < 3; i++) {
        await VoiceRequest(ownerId: 'c').run(sweep);
      }
      final row = await database.select(database.messages).getSingle();
      final snapshot = jsonDecode(row.rawPayload!);
      expect(snapshot['bg_reprocessed'], true);
      final projections = await projectCanonicalRaw();
      final audio = projections.expand((message) => message.audios).single;
      expect(audio.url, 'https://example.invalid/audio.wav');
      expect(audio.text, '抱抱你');
      expect(projections.map((message) => message.displayText), [
        '前文',
        '[语音]',
        '[图片：月亮]后文',
      ]);
      await sweep();
      expect(send.calls, 3);
    },
  );

  test(
    'a real prepared audio segment belongs to the same atomic raw snapshot',
    () async {
      manager = _OfflineTts();
      addTearDown(() {
        manager?.dispose();
        manager = null;
      });
      enableTts = true;
      final task = VoiceRequest(ownerId: 'c').run(sweep);
      await manager!.entered.future.timeout(const Duration(seconds: 3));
      manager!.complete();
      await task;
      expect(container.read(chatStatusProvider), ChatStatus.idle);
      final raw = await database.select(database.messages).getSingle();
      expect(jsonDecode(raw.rawPayload!)['bg_reprocessed'], true);
      final projections = await projectCanonicalRaw();
      expect(
        projections.where((message) => message.audios.isNotEmpty),
        hasLength(1),
      );
      final audio = projections.expand((message) => message.audios).single;
      expect(audio.url, 'https://example.invalid/audio.wav');
      expect(audio.text, '抱抱你');
      expect(audio.unread, true);
      expect(projections.map((message) => message.displayText), [
        '正文',
        '[语音]',
        '晚饭吃了吗',
      ]);
      expect((await mappings.getByRawMessage(_id)).length, projections.length);
    },
  );

  test(
    'enrichment patches its raw without discarding an unrelated stream draft',
    () async {
      final cache = container.read(conversationTimelineCacheProvider);
      await cache.loadCachedMessages('c');
      await cache.replaceMessagesTransient(
        conversationId: 'c',
        messages: [
          model.Message(
            id: 'draft',
            sourceMessageId: 'inflight',
            role: 'assistant',
            content: 'still streaming',
            createdAt: DateTime.now(),
          ),
        ],
      );
      await sweep();
      final messages = await cache.loadCachedMessages('c');
      expect(messages.any((m) => m.id == 'draft'), true);
      expect(messages.any((m) => m.sourceMessageId == _id), true);
      expect(await database.select(database.messages).get(), hasLength(1));
    },
  );

  test('a synced deletion during plugin work is not resurrected', () async {
    container.read(chatSendServiceProvider);
    send.duringProcessing = () => database.customStatement(
      'UPDATE messages SET deleted_at=123 WHERE id=?',
      [_id],
    );
    await sweep();
    final row = await database.select(database.messages).getSingle();
    expect(row.deletedAt, 123);
    expect(jsonDecode(row.rawPayload!)['bg_reprocessed'], isNot(true));
    expect(await mappings.getByRawMessage(_id), isEmpty);
  });

  test(
    'reprocessing retains one raw identity, timestamp and complete projections; repeat is inert',
    () async {
      await sweep();
      final rows = await database.select(database.messages).get();
      expect(rows, hasLength(1));
      expect(rows.single.id, _id);
      expect(rows.single.createdAt, at);
      expect(rows.single.deletedAt, isNull);
      final payload = jsonDecode(rows.single.rawPayload!);
      expect(payload['bg_reprocessed'], true);
      final projections = await projectCanonicalRaw();
      expect(
        projections.map((message) => message.displayText).join(),
        '正文抱抱你晚饭吃了吗',
      );
      final maps = await mappings.getByRawMessage(_id);
      expect(maps, isNotEmpty);
      expect(
        maps.every((m) => m.rawMessageId == _id && m.createdAt == at),
        true,
      );
      await sweep();
      expect(send.calls, 1);
      expect(await database.select(database.messages).get(), hasLength(1));
    },
  );
  for (final failure in ['plugin', 'delivery']) {
    test(
      '$failure failure preserves old visible message and allows retry',
      () async {
        container.read(chatSendServiceProvider);
        send.fail = failure == 'plugin';
        mappings.fail = failure == 'delivery';
        await sweep();
        final rows = await database.select(database.messages).get();
        expect(rows, hasLength(1));
        expect(rows.single.deletedAt, isNull);
        expect(rows.single.content, _body);
        expect(
          jsonDecode(rows.single.rawPayload!)['bg_reprocessed'],
          isNot(true),
        );
        send.fail = false;
        mappings.fail = false;
        await sweep();
        expect(
          jsonDecode(
            (await database.select(database.messages).getSingle()).rawPayload!,
          )['bg_reprocessed'],
          true,
        );
      },
    );
  }
}
