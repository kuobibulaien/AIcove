import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:aicove_flutter/src/core/database/database.dart' as db;
import 'package:aicove_flutter/src/core/database/database_provider.dart';
import 'package:aicove_flutter/src/core/database/repositories/repositories.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_claim_store.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_dispatch_service.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_trigger.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_trigger_storage.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/proactive_reply_generator.dart';
import 'package:aicove_flutter/src/features/chat/domain/conversation.dart';
import 'package:aicove_flutter/src/features/chat/services/conversation_short_window_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:aicove_flutter/src/features/chat/services/chat_send_service.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../../../tool/chat_segmented_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _Generator extends ProactiveReplyGenerator {
  _Generator(super.ref, this.entered, this.release);
  final Completer<void> entered;
  final Completer<void> release;
  @override
  Future<String> generate({
    required Conversation conversation,
    required String? reminder,
    required String turnId,
    DateTime? requestTime,
  }) async {
    entered.complete();
    await release.future;
    return '迟到的主动问候';
  }
}

class _CountingSend extends ChatSendService {
  _CountingSend(super.ref);
  int projections = 0;
  Future<void> Function()? beforeProjection;
  @override
  Future<ApiCallResult> processAssistantReplyWithPlugins({
    required Conversation conv,
    required String rawReplyText,
  }) async {
    projections++;
    await beforeProjection?.call();
    return super.processAssistantReplyWithPlugins(
      conv: conv,
      rawReplyText: rawReplyText,
    );
  }
}

class _PausingConversations extends ConversationRepository {
  _PausingConversations(super.db);
  int lookups = 0;
  int? pauseOnLookup;
  Future<void> Function()? pause;
  @override
  Future<db.Conversation?> getById(String id) async {
    if (++lookups == pauseOnLookup && pause != null) {
      final action = pause!;
      pause = null;
      await action();
    }
    return super.getById(id);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SegmentedChatFixture fixture;
  late Completer<void> entered;
  late Completer<void> release;
  late Directory directory;
  final oldPaths = PathProviderPlatform.instance;
  final storage = AutoReplyTriggerStorage();

  setUpAll(() async {
    final output = await Directory(
      'build/dispatch_generation_integrity',
    ).create(recursive: true);
    directory = await output.createTemp();
    PathProviderPlatform.instance = _Paths(directory.path);
  });
  tearDownAll(() async {
    await Future<void>.delayed(const Duration(milliseconds: 300));
    PathProviderPlatform.instance = oldPaths;
    await directory.delete(recursive: true);
  });
  setUp(() async {
    entered = Completer<void>();
    release = Completer<void>();
    fixture = await SegmentedChatFixture.create(
      historyCount: 0,
      extraOverrides: [
        chatSendServiceProvider.overrideWith((ref) => _CountingSend(ref)),
        proactiveReplyGeneratorProvider.overrideWith(
          (ref) => _Generator(ref, entered, release),
        ),
        conversationRepositoryProvider.overrideWith(
          (ref) => _PausingConversations(ref.watch(databaseProvider)),
        ),
      ],
    );
  });
  tearDown(() async {
    if (!release.isCompleted) release.complete();
    await fixture.dispose();
  });

  AutoReplyTrigger trigger() => AutoReplyTrigger(
    id: 'trigger',
    title: '主动问候',
    type: AutoReplyTriggerType.delay,
    status: AutoReplyTriggerStatus.pending,
    createdAt: DateTime.now(),
    nextFireAt: DateTime.now(),
    allowNight: true,
    requireExact: false,
    delayMinutes: 0,
    manual: true,
    conversationId: fixture.conversation.id,
  );

  for (final invalidation in [
    'delete_conversation',
    'delete_trigger',
    'pause_trigger',
    'expire_trigger',
  ]) {
    test('生成期间 $invalidation，生成结束不写入消息', () async {
      final original = trigger();
      await storage.saveTriggers([original]);
      final token = await AutoReplyClaimStore(fixture.database).tryClaim(
        triggerId: original.id,
        claimedBy: AutoReplyClaimOwner.foreground,
      );
      final sending = fixture.container
          .read(autoReplyDispatchServiceProvider)
          .dispatchTrigger(original, claimToken: token);
      await entered.future.timeout(const Duration(seconds: 10));
      if (invalidation == 'delete_conversation') {
        final now = DateTime.now().millisecondsSinceEpoch;
        await fixture.container
            .read(conversationRepositoryProvider)
            .softDelete(fixture.conversation.id, now, now + 1000);
      } else {
        final status = switch (invalidation) {
          'pause_trigger' => AutoReplyTriggerStatus.paused,
          'expire_trigger' => AutoReplyTriggerStatus.expired,
          _ => AutoReplyTriggerStatus.deleted,
        };
        await storage.saveTriggers([original.copyWith(status: status)]);
      }
      release.complete();
      final result = await sending;
      expect(result.success, isFalse);
      expect(result.retryable, isFalse);
      expect(
        (fixture.container.read(chatSendServiceProvider) as _CountingSend)
            .projections,
        0,
      );
      expect(
        await fixture.container
            .read(messageRepositoryProvider)
            .getAllByConversationOrderedStable(fixture.conversation.id),
        isEmpty,
      );
    });
  }

  test('cached media remains private until plugins finish', () async {
    final original = trigger().copyWith(
      cachedContent: '早安<image>月亮</image>',
      preparedAt: DateTime.now(),
    );
    await storage.saveTriggers([original]);
    final claims = AutoReplyClaimStore(fixture.database);
    final token = await claims.tryClaim(
      triggerId: original.id,
      claimedBy: 'alarm',
    );
    final send =
        fixture.container.read(chatSendServiceProvider) as _CountingSend;
    final id = 'bg_trigger_${original.id}';
    final prefs = await SharedPreferences.getInstance();
    final cache = fixture.container.read(conversationTimelineCacheProvider);
    await cache.loadCachedMessages(fixture.conversation.id);
    send.beforeProjection = () async {
      entered.complete();
      await release.future;
    };
    final sending = fixture.container
        .read(autoReplyDispatchServiceProvider)
        .dispatchTrigger(original, claimToken: token);
    await entered.future.timeout(const Duration(seconds: 5));
    expect(
      cache
          .peekWindow(conversationId: fixture.conversation.id, limit: 10)!
          .messages,
      isEmpty,
    );
    expect(
      await fixture.container.read(messageRepositoryProvider).getById(id),
      isNull,
    );
    final draft =
        jsonDecode(prefs.getString('local.bg_pending_delivery.$id')!) as Map;
    final payload = draft['rawPayload'] as Map;
    expect(payload['proactive'], true);
    expect(
      payload['bg_origin_device_id'],
      isA<String>().having((id) => id.isNotEmpty, 'nonempty', true),
    );
    expect(
      (await claims.stateOf(original.id) as AutoReplyClaimDelivered).messageId,
      id,
    );
    release.complete();
    expect((await sending).success, true);
    expect(prefs.containsKey('local.bg_pending_delivery.$id'), false);
    final finalRow =
        (await fixture.container
                .read(messageRepositoryProvider)
                .getAllByConversationOrderedStable(fixture.conversation.id))
            .single;
    expect(finalRow.id, id);
    expect(jsonDecode(finalRow.rawPayload!)['bg_reprocessed'], true);
    expect(
      (await fixture.container
              .read(conversationRepositoryProvider)
              .getById(fixture.conversation.id))!
          .unreadCount,
      1,
    );
    expect(
      (await fixture.container
              .read(autoReplyDispatchServiceProvider)
              .dispatchTrigger(original, claimToken: token))
          .reason,
      AutoReplyDispatchResult.supersededReason,
    );
    expect(send.projections, 1);
  });

  for (final change in ['new_user', 'cancel', 'elapsed_window']) {
    test(
      'claimed media rechecks context but not elapsed time: $change',
      () async {
        final original = trigger().copyWith(
          manual: false,
          cachedContent: '早安<image>月亮</image>',
          preparedAt: DateTime.now(),
        );
        await storage.saveTriggers([original]);
        final token = await AutoReplyClaimStore(
          fixture.database,
        ).tryClaim(triggerId: original.id, claimedBy: 'alarm');
        final send =
            fixture.container.read(chatSendServiceProvider) as _CountingSend;
        send.beforeProjection = () async {
          if (change == 'new_user') {
            await fixture.database
                .into(fixture.database.messages)
                .insert(
                  db.MessagesCompanion.insert(
                    id: 'user',
                    role: 'user',
                    conversationId: original.conversationId,
                    content: '我在',
                    createdAt: DateTime.now().millisecondsSinceEpoch,
                  ),
                );
          } else {
            await storage.saveTriggers([
              change == 'cancel'
                  ? original.copyWith(status: AutoReplyTriggerStatus.paused)
                  : original.copyWith(
                      plannedFireAt: DateTime.now().subtract(
                        const Duration(hours: 3),
                      ),
                    ),
            ]);
          }
        };
        final result = await fixture.container
            .read(autoReplyDispatchServiceProvider)
            .dispatchTrigger(original, claimToken: token);
        expect(send.projections, 1);
        final delivered = change == 'elapsed_window';
        expect(result.success, delivered);
        expect(
          (await fixture.database.select(fixture.database.messages).get())
              .where((m) => m.role == 'assistant'),
          hasLength(delivered ? 1 : 0),
        );
        expect(
          (await SharedPreferences.getInstance()).containsKey(
            'local.bg_pending_delivery.bg_trigger_${original.id}',
          ),
          false,
        );
      },
    );
  }

  test('lost claim never runs delivery processors', () async {
    final original = trigger();
    await storage.saveTriggers([original]);
    final claims = AutoReplyClaimStore(fixture.database);
    await claims.tryClaim(triggerId: original.id, claimedBy: 'other');
    final sending = fixture.container
        .read(autoReplyDispatchServiceProvider)
        .dispatchTrigger(original, claimToken: 'stale-token');
    await entered.future;
    release.complete();
    expect((await sending).reason, AutoReplyDispatchResult.supersededReason);
    expect(
      (fixture.container.read(chatSendServiceProvider) as _CountingSend)
          .projections,
      0,
    );
  });

  test('media processing failure delivers a retryable snapshot', () async {
    final original = trigger().copyWith(
      cachedContent: '早安<image>月亮</image>',
      preparedAt: DateTime.now(),
    );
    await storage.saveTriggers([original]);
    final claims = AutoReplyClaimStore(fixture.database);
    final token = await claims.tryClaim(
      triggerId: original.id,
      claimedBy: 'test',
    );
    final send =
        fixture.container.read(chatSendServiceProvider) as _CountingSend;
    send.beforeProjection = () async {
      final claim =
          await claims.stateOf(original.id) as AutoReplyClaimDelivered;
      expect(claim.messageId, 'bg_trigger_${original.id}');
      throw StateError('response factory failed');
    };
    final result = await fixture.container
        .read(autoReplyDispatchServiceProvider)
        .dispatchTrigger(original, claimToken: token);
    expect(send.projections, 1);
    expect(result.success, isTrue);
    expect(result.retryable, isFalse);
    final messages = await fixture.container
        .read(messageRepositoryProvider)
        .getAllByConversationOrderedStable(fixture.conversation.id);
    expect(messages.single.id, 'bg_trigger_${original.id}');
    expect(jsonDecode(messages.single.rawPayload!)['bg_reprocessed'], false);
  });

  test('写入前检查通过后、发布前被暂停，不写入消息', () async {
    final original = trigger();
    await storage.saveTriggers([original]);
    final token = await AutoReplyClaimStore(fixture.database).tryClaim(
      triggerId: original.id,
      claimedBy: AutoReplyClaimOwner.foreground,
    );
    final repository =
        fixture.container.read(conversationRepositoryProvider)
            as _PausingConversations;
    // The first lookup after generation is the pre-check; pause right after
    // it, before the raw message is published.
    repository.pauseOnLookup = 2;
    repository.pause = () => storage.saveTriggers([
      original.copyWith(status: AutoReplyTriggerStatus.paused),
    ]);
    final sending = fixture.container
        .read(autoReplyDispatchServiceProvider)
        .dispatchTrigger(original, claimToken: token);
    await entered.future.timeout(const Duration(seconds: 10));
    repository.lookups = 0;
    release.complete();
    final result = await sending;
    expect(repository.pause, isNull);
    expect(result.success, isFalse);
    expect(
      await fixture.container
          .read(messageRepositoryProvider)
          .getAllByConversationOrderedStable(fixture.conversation.id),
      isEmpty,
    );
  });

  test('纯文字表单试发使用独立编号，不启动插件链', () async {
    final sending = fixture.container
        .read(autoReplyDispatchServiceProvider)
        .dispatchTestTrigger(trigger());
    await entered.future.timeout(const Duration(seconds: 10));
    release.complete();
    expect((await sending).success, isTrue);
    expect(
      (fixture.container.read(chatSendServiceProvider) as _CountingSend)
          .projections,
      0,
    );
    final messages = await fixture.container
        .read(messageRepositoryProvider)
        .getAllByConversationOrderedStable(fixture.conversation.id);
    expect(messages.single.id, startsWith('bg_test_'));
    expect(messages.single.content, '迟到的主动问候');
  });
}
