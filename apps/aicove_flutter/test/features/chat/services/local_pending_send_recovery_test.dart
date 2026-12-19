import 'package:aicove_flutter/src/core/database/database.dart' as db;
import 'package:aicove_flutter/src/core/database/database_provider.dart';
import 'package:aicove_flutter/src/core/database/repositories/message_repository.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/analyzer_scheduler.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_trigger_controller.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/context_analyzer.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/conversation_proactive_state.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/conversation_proactive_state_storage.dart';
import 'package:aicove_flutter/src/features/chat/chat_actions.dart'
    show chatActionsProvider;
import 'package:aicove_flutter/src/features/chat/conversation_providers.dart';
import 'package:aicove_flutter/src/features/chat/domain/conversation.dart';
import 'package:aicove_flutter/src/features/chat/domain/message.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_history_store.dart';
import 'package:aicove_flutter/src/features/chat/services/local_pending_send_registry.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _convId = 'preset_nahida';

class _TestConversations extends ConversationsNotifier {
  @override
  Future<List<Conversation>> build() async => [
    Conversation(
      id: _convId,
      title: '纳西妲',
      displayName: '纳西妲',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      enabledPlugins: const ['trigger'],
    ),
  ];
}

class _CountingAnalyzer extends ContextAnalyzer {
  _CountingAnalyzer(super.ref);
  int calls = 0;

  @override
  Future<ContextAnalysisDecision?> analyze(
    Conversation conversation, {
    required ConversationProactiveState proactiveState,
  }) async {
    calls++;
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late db.AppDatabase database;
  late ProviderContainer container;
  late DateTime fakeNow;
  late _CountingAnalyzer analyzer;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LocalPendingSendRegistry.setProcessRunIdForTest('proc_old');
    fakeNow = DateTime(2026, 12, 15, 16, 14, 8);
    database = db.AppDatabase.forTesting(NativeDatabase.memory());
    await database.into(database.conversations).insert(
      db.ConversationsCompanion.insert(
        id: _convId,
        title: '纳西妲',
        displayName: '纳西妲',
        createdAt: fakeNow.millisecondsSinceEpoch,
        updatedAt: fakeNow.millisecondsSinceEpoch,
      ),
    );
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        messageRepositoryProvider.overrideWith(
          (ref) => MessageRepository(
            ref.watch(databaseProvider),
            now: () => fakeNow,
          ),
        ),
        conversationsProvider.overrideWith(_TestConversations.new),
        contextAnalyzerProvider.overrideWith(
          (ref) => analyzer = _CountingAnalyzer(ref),
        ),
      ],
    );
    await container.read(conversationsProvider.future);
    await container.read(autoReplyTriggersProvider.future);
    container.read(contextAnalyzerProvider);
  });

  tearDown(() async {
    container.dispose();
    await database.close();
  });

  test(
    'cold start immediately recovers dead local sending message at 16 min while preserving remote sending row',
    () async {
      final history = container.read(chatHistoryStoreProvider);
      final localUserMsg = Message(
        id: 'local_msg_1614',
        role: 'user',
        content: 'hello',
        createdAt: fakeNow,
        status: 'sending',
      );
      await history.appendUserMessage(
        conversationId: _convId,
        message: localUserMsg,
        displayText: 'hello',
      );

      // Simulate a legacy remote device's sending row synced without local registry entry.
      await database.into(database.messages).insert(
        db.MessagesCompanion.insert(
          id: 'remote_legacy_sending',
          conversationId: _convId,
          role: 'user',
          content: 'from other device',
          status: const Value('sending'),
          createdAt: fakeNow.millisecondsSinceEpoch,
        ),
      );

      // Simulate process death + cold start 16 minutes later (< 30 min threshold).
      LocalPendingSendRegistry.setProcessRunIdForTest('proc_new');
      fakeNow = fakeNow.add(const Duration(minutes: 16));

      await container.read(chatActionsProvider).recoverAllStaleLocalSends();

      final repo = container.read(messageRepositoryProvider);
      final recoveredLocal = await repo.getById('local_msg_1614');
      final untouchedRemote = await repo.getById('remote_legacy_sending');
      expect(recoveredLocal?.status, 'failed');
      expect(untouchedRemote?.status, 'sending');
      expect(
        await LocalPendingSendRegistry.staleMessageIds(conversationId: _convId),
        isEmpty,
      );
    },
  );

  test(
    'proactive analyzer does not restore or run when last user turn is sending or failed',
    () async {
      final history = container.read(chatHistoryStoreProvider);
      final userMsg = Message(
        id: 'msg_1614',
        role: 'user',
        content: 'hello',
        createdAt: fakeNow,
        status: 'sending',
      );
      await history.appendUserMessage(
        conversationId: _convId,
        message: userMsg,
        displayText: 'hello',
      );

      // Simulate persisted state after process kill 16 minutes later.
      await ConversationProactiveStateStorage().saveStates({
        _convId: ConversationProactiveState(
          conversationId: _convId,
          mode: ConversationProactiveMode.active,
          lastUserMessageId: userMsg.id,
          lastUserAt: fakeNow,
          observingUntil: fakeNow.add(const Duration(minutes: 5)),
        ),
      });

      final scheduler = container.read(analyzerSchedulerProvider);
      await scheduler.refreshFromStorage();
      scheduler.scheduleAnalysis(
        conversationId: _convId,
        delay: Duration.zero,
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(analyzer.calls, 0);

      // Now recover to failed: still must NOT trigger proactive analysis.
      LocalPendingSendRegistry.setProcessRunIdForTest('proc_new');
      await container.read(chatActionsProvider).recoverAllStaleLocalSends();
      await scheduler.refreshFromStorage();
      scheduler.scheduleAnalysis(
        conversationId: _convId,
        delay: Duration.zero,
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(analyzer.calls, 0);
    },
  );

  test('canonicalContextWindow without endBefore excludes failed messages', () {
    final now = DateTime(2026, 12, 15, 16, 14);
    final window = ChatHistoryStore.canonicalContextWindow(
      allMessages: [
        Message(id: 'u1', role: 'user', content: 'ok', createdAt: now, status: 'sent'),
        Message(id: 'a1', role: 'assistant', content: 'reply', createdAt: now, status: 'sent'),
        Message(id: 'u2', role: 'user', content: 'failed', createdAt: now, status: 'failed'),
      ],
      contextStartId: null,
      limit: 30,
    );
    expect(window.map((m) => m.id), ['u1', 'a1']);
  });
}
