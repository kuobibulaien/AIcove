import 'dart:convert';
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aicove_flutter/src/core/app_logger.dart';
import 'package:aicove_flutter/src/core/database/database.dart' as db;
import 'package:aicove_flutter/src/core/database/database_provider.dart';
import 'package:aicove_flutter/src/core/models/block_status.dart';
import 'package:aicove_flutter/src/core/models/message_block.dart';
import 'package:aicove_flutter/src/core/utils/message_formatter.dart';
import 'package:aicove_flutter/src/features/chat/application/active_stream_projection.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/proactive_planner.dart';
import 'package:aicove_flutter/src/features/chat/domain/chat_timeline_deletion.dart';
import 'package:aicove_flutter/src/features/chat/chat_actions.dart';
import 'package:aicove_flutter/src/features/chat/chat_layer_providers.dart';
import 'package:aicove_flutter/src/features/chat/conversation_providers.dart';
import 'package:aicove_flutter/src/features/chat/domain/conversation.dart';
import 'package:aicove_flutter/src/features/chat/domain/message.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_history_store.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_send_service.dart';
import 'package:aicove_flutter/src/features/observability/trace_models.dart';
import 'package:aicove_flutter/src/features/settings/app_settings.dart';

import 'edit_regenerate_audit_test.dart' show AuditHistory, AuditSettings, auditSettings;

class _ControlledSend extends ChatSendService {
  _ControlledSend(
    super.ref,
    this.settings, {
    required this.emitDelta,
    this.fail = false,
    this.empty = false,
  });

  final AppSettings settings;
  final bool emitDelta;
  final bool fail;
  final bool empty;
  final requests = <(List<String>, String?, DateTime?, bool)>[];
  String? lastUserContent;
  int responses = 0;
  final processedReplies = <String>[];
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<ApiConfig> prepareApiConfig({
    required Conversation conv,
    required List<Message> history,
    required String? userText,
    TraceLogger? trace,
    String? overrideModel,
    String? conversationId,
    TraceContext? traceContext,
    DateTime? requestTime,
    bool persistSideEffects = true,
    bool deferReminders = false,
    bool forceInlineImageRoute = false,
  }) async {
    requests.add((
      history.map((m) => m.id).toList(),
      userText,
      requestTime,
      forceInlineImageRoute,
    ));
    return ApiConfig(
      settings: settings,
      modelFullId: overrideModel ?? settings.defaultModelName,
      providerApiBase: settings.apiBaseUrl,
      providerApiKey: null,
      customConfig: const {},
      messages: const [],
      tools: null,
      enabledPluginIds: null,
      modelTemperature: null,
      modelTopP: null,
      modelContextMessageLimit: null,
    );
  }

  @override
  Future<ApiCallResult> processAssistantReplyWithPlugins({
    required Conversation conv,
    required String rawReplyText,
  }) async {
    processedReplies.add(rawReplyText);
    return ApiCallResult(
      replyText: rawReplyText,
      processedText: rawReplyText,
      pluginEvents: const [],
      toolResults: const [],
    );
  }

  @override
  Future<ApiCallResult> executeApiCall({
    required ApiConfig config,
    required String sessionId,
    required String? userText,
    String? turnId,
    TraceLogger? trace,
    void Function(String toolName)? onToolExecuting,
    bool enableStreaming = false,
    void Function(String delta)? onStreamTextDelta,
    void Function()? onStreamTextReset,
    void Function()? onStreamToolCallObserved,
    void Function()? onStreamingFallback,
  }) async {
    lastUserContent = config.messages.lastOrNull?['content']?.toString();
    if (emitDelta) onStreamTextDelta!('还没结束');
    if (!started.isCompleted) started.complete();
    await release.future;
    if (fail) throw StateError('generation failed before content');
    final text = empty
        ? ''
        : emitDelta
        ? '还没结束'
        : '新回复 ${++responses}';
    return ApiCallResult(
      replyText: text,
      processedText: text,
      pluginEvents: const [],
      toolResults: const [],
      reasoning: '',
    );
  }
}

class _FailingCommitHistory extends AuditHistory {
  _FailingCommitHistory(super.messages);

  final attempted = Completer<void>();

  @override
  Future<Future<void> Function()> prepareTruncateAfterMessage({
    required String conversationId,
    required String anchorMessageId,
  }) async => () async {
        if (!attempted.isCompleted) attempted.complete();
        throw StateError('truncate commit failed');
      };
}

bool _placeholder(Message m) =>
    m.role == 'assistant' &&
    m.status == 'sending' &&
    (m.blocks?.whereType<TextBlock>().any((b) =>
            b.status == BlockStatus.streaming && b.content.trim() == '生成中...') ??
        false);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final scenario in [
    'tail',
    'middle',
    'failure',
    'empty',
    'cancel',
    'stream',
    'greeting',
    'tagged',
    'delete',
  ]) {
    test('proactive round: $scenario', () async {
      SharedPreferences.setMockInitialValues({});
      final now = DateTime.now();
      final database = db.AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(database.close);
      final conv = Conversation(
        id: 'proactive',
        title: 'test',
        displayName: 'test',
        createdAt: now,
        updatedAt: now,
      );
      await database
          .into(database.conversations)
          .insert(
            db.ConversationsCompanion.insert(
              id: conv.id,
              title: conv.title,
              displayName: conv.displayName,
              createdAt: now.millisecondsSinceEpoch,
              updatedAt: now.millisecondsSinceEpoch,
            ),
          );
      final ids = scenario == 'greeting'
          ? ['msg_greeting_proactive', 'p1']
          : scenario == 'tagged'
          ? ['u1', 'tagged']
          : ['u1', 'a1', 'p1', 'bg_trigger_p2', 'p3'];
      for (final (i, id) in ids.indexed) {
        await database
            .into(database.messages)
            .insert(
              db.MessagesCompanion.insert(
                id: id,
                conversationId: conv.id,
                role: id == 'u1' ? 'user' : 'assistant',
                content: id == 'u1' ? '旧用户问题' : id,
                rawPayload: id == 'tagged'
                    ? Value(
                        jsonEncode({
                          'proactive': true,
                          'proactiveKind': 'new_topic',
                        }),
                      )
                    : const Value.absent(),
                createdAt: now
                    .subtract(Duration(minutes: 30 - i))
                    .millisecondsSinceEpoch,
              ),
            );
      }
      final settings = auditSettings.copyWith(
        defaultModelName: 'openai:gpt-4o-mini',
      );
      late _ControlledSend send;
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(database),
          activeConversationProvider.overrideWith((ref) => conv),
          appSettingsProvider.overrideWith(
            () => AuditSettings(Future.value(settings)),
          ),
          chatSendServiceProvider.overrideWith(
            (ref) => send = _ControlledSend(
              ref,
              settings,
              emitDelta: scenario == 'stream',
              fail: scenario == 'failure',
              empty: scenario == 'empty',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(chatSendServiceProvider);
      await container.read(appSettingsProvider.future);
      final store = container.read(chatHistoryStoreProvider);
      final actions = container.read(chatActionsProvider);
      if (scenario == 'delete') {
        expect(
          await store.resolveTimelineDeleteRawMessageIds(
            conv.id,
            const ChatTimelineDeletePlan(turnAnchorMessageIdsToDelete: ['u1']),
          ),
          {'u1', 'a1'},
        );
        await store.executeTimelineDeletePlan(
          conv.id,
          const ChatTimelineDeletePlan(
            turnAnchorMessageIdsToDelete: ['bg_trigger_p2'],
          ),
        );
        expect((await store.loadAllRawMessages(conv.id)).map((m) => m.id), [
          'u1',
          'a1',
          'p1',
          'p3',
        ]);
        return;
      }
      final index = scenario == 'middle' ? 3 : ids.length - 1;
      final target = ids[index];
      expect(await actions.peekTextRegenerate(target), isNull);
      if (scenario != 'cancel' && scenario != 'stream') send.release.complete();
      final before = DateTime.now();
      final pending = actions.regenerate(target, guidance: '换一种说法');
      if (scenario == 'cancel') {
        try {
          await send.started.future.timeout(const Duration(seconds: 5));
          await actions.interruptCurrentGeneration();
        } finally {
          send.release.complete();
          await pending;
        }
      } else if (scenario == 'stream') {
        try {
          await send.started.future.timeout(const Duration(seconds: 5));
          final deadline = DateTime.now().add(const Duration(seconds: 5));
          while (await store.isRawMessageActive(
            conversationId: conv.id,
            messageId: target,
          )) {
            if (DateTime.now().isAfter(deadline)) {
              fail('old reply was not removed after the first delta');
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          expect(
            (await store.loadAllRawMessages(conv.id)).map((m) => m.id),
            ids.take(index),
          );
        } finally {
          send.release.complete();
          await pending;
        }
      } else {
        await pending;
      }
      final after = await store.loadAllRawMessages(conv.id);
      final beforeTarget = ids.take(index).toList();
      expect(send.requests.single.$1, beforeTarget);
      expect(send.requests.single.$3, isNotNull);
      expect(send.requests.single.$3!.isBefore(before), isFalse);
      expect(send.requests.single.$4, isTrue);
      expect(
        send.lastUserContent,
        contains(ProactiveTimeText.clock(send.requests.single.$3!)),
      );
      expect(
        send.lastUserContent,
        allOf(contains('换一种说法'), isNot(contains('旧用户问题'))),
      );
      if (['failure', 'empty', 'cancel'].contains(scenario)) {
        expect(after.map((m) => m.id), ids);
        return;
      }
      expect(container.read(conversationErrorProvider(conv.id)), isNull);
      expect(send.processedReplies.single, isNotEmpty);
      expect(after.map((m) => m.id), [...beforeTarget, after.last.id]);
      expect(after.last.id, isNot(target));
      expect(after.last.rawPayload, containsPair('proactive', true));
      expect(
        after.last.rawPayload,
        containsPair(
          'proactiveKind',
          scenario == 'tagged' ? 'new_topic' : 'continue_chat',
        ),
      );
      if (scenario == 'tail') {
        final projected = (await store.loadProjectedMessagesFromRawStore(
          conv.id,
        )).last;
        expect(projected.rawPayload, containsPair('proactive', true));
        expect(await actions.peekTextRegenerate(projected.id), isNull);
        await actions.regenerate(projected.id);
        final repeated = await store.loadAllRawMessages(conv.id);
        expect(repeated.map((m) => m.id), [...beforeTarget, repeated.last.id]);
        expect(repeated.last.id, isNot(after.last.id));
        expect(repeated.last.rawPayload, containsPair('proactive', true));
      }
    });
  }

  for (final activeChannel in [false, true]) {
    for (final scenario in ['no delta', 'unsealed delta', 'truncate failure']) {
      test('重生成 $scenario，活跃通道=$activeChannel', () async {
        SharedPreferences.setMockInitialValues({});
        final now = DateTime(2026, 1, 1);
        final user = Message(id: 'u', role: 'user', content: '你好', createdAt: now);
        final old = Message(
          id: 'old', role: 'assistant', content: '旧回复', status: 'sent',
          createdAt: now.add(const Duration(seconds: 1)),
        );
        final conv = Conversation(
          id: 'regenerate', title: 'test', displayName: 'test',
          createdAt: now, updatedAt: now, messages: [user, old],
        );
        final database = db.AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(database.close);
        await database.into(database.conversations).insert(
          db.ConversationsCompanion.insert(
            id: conv.id, title: conv.title, displayName: conv.displayName,
            createdAt: now.millisecondsSinceEpoch,
            updatedAt: now.millisecondsSinceEpoch,
          ),
        );
        for (final m in [user, old]) {
          await database.into(database.messages).insert(db.MessagesCompanion.insert(
            id: m.id, conversationId: conv.id, role: m.role, content: m.content,
            createdAt: m.createdAt.millisecondsSinceEpoch,
          ));
        }
        final settings = auditSettings.copyWith(
          defaultModelName: 'openai:gpt-4o-mini',
          defaultChatModels: const ['openai:gpt-4o-mini'],
          messageChunkingEnabled: true,
          messageFormatConfig: const MessageFormatConfig(
            enableChunking: true,
            chunkPunctuations: ['。', '！', '？'],
            minSegmentLength: 1,
          ),
        );
        final failure = scenario == 'truncate failure'
            ? _FailingCommitHistory([user, old]) : null;
        late _ControlledSend send;
        final container = ProviderContainer(overrides: [
          databaseProvider.overrideWithValue(database),
          activeConversationProvider.overrideWith((ref) => conv),
          appSettingsProvider.overrideWith(() => AuditSettings(Future.value(settings))),
          streamProjectionPolicyProvider.overrideWithValue(
            StreamProjectionPolicy(useActiveStreamChannel: activeChannel),
          ),
          if (failure != null) chatHistoryPortProvider.overrideWithValue(failure),
          chatSendServiceProvider.overrideWith((ref) => send = _ControlledSend(
            ref, settings, emitDelta: scenario != 'no delta',
          )),
        ]);
        addTearDown(container.dispose);
        container.read(chatSendServiceProvider);
        await container.read(appSettingsProvider.future);
        final store = container.read(chatHistoryStoreProvider);
        final initial = await store.loadCachedTimelineMessages(conv.id);
        expect(initial.any((m) => m.id == old.id), isTrue);
        final pending = container.read(chatActionsProvider).regenerate(old.id);
        addTearDown(() async {
          if (!send.release.isCompleted) send.release.complete();
          await pending;
        });
        await send.started.future.timeout(const Duration(seconds: 5));
        if (failure != null) {
          await failure.attempted.future.timeout(const Duration(seconds: 5));
          await Future<void>.delayed(const Duration(milliseconds: 550));
        } else {
          await Future<void>.delayed(Duration(milliseconds: scenario == 'no delta' ? 650 : 300));
        }
        final timeline = await store.loadCachedTimelineMessages(conv.id);
        final projection = container.read(activeStreamProjectionsProvider)[conv.id];
        final hasPlaceholder = timeline.any(_placeholder) ||
            projection?.phase == ActiveStreamPhase.thinking;
        if (scenario == 'no delta') {
          expect(timeline.any((m) => m.id == old.id && m.displayText == '旧回复'), isTrue);
          expect(hasPlaceholder, isFalse);
        } else if (failure != null) {
          expect(timeline.any((m) => m.id == old.id), isTrue);
          expect(hasPlaceholder, isFalse);
          send.release.complete();
          await pending;
          expect(container.read(conversationErrorProvider(conv.id)), contains('truncate commit failed'));
          expect((await store.loadCachedTimelineMessages(conv.id)).any(_placeholder), isFalse);
          expect(container.read(activeStreamProjectionsProvider)[conv.id], isNull);
        } else {
          expect(timeline.any((m) => m.id == old.id), isFalse);
          expect(hasPlaceholder, isTrue);
        }
      });
    }
  }
}
