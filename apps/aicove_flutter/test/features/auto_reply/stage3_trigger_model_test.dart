import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_trigger.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final at = DateTime(2026, 10, 26, 23, 30);
  final trigger = AutoReplyTrigger(
    id: 't',
    title: 't',
    type: AutoReplyTriggerType.delay,
    status: AutoReplyTriggerStatus.pending,
    createdAt: at,
    nextFireAt: at,
    allowNight: false,
    requireExact: false,
    delayMinutes: 0,
    manual: true,
    conversationId: 'c',
    lastFiredAt: at,
    contactId: 'legacy',
    prompt: 'prompt',
    reachOutKind: 'check_in',
    cachedContent: 'cached',
    contextSnapshot: 'snapshot',
    contextLastUserMessageId: 'u',
    contextLastUserMessageAt: at,
    preparedAt: at,
    expireReason: 'old failure',
  );

  test(
    'copyWith can clear every nullable field without losing omitted values',
    () {
      expect(trigger.copyWith().toJson(), trigger.toJson());
      final cleared = trigger.copyWith(
        lastFiredAt: null,
        contactId: null,
        prompt: null,
        reachOutKind: null,
        cachedContent: null,
        contextSnapshot: null,
        contextLastUserMessageId: null,
        contextLastUserMessageAt: null,
        preparedAt: null,
        expireReason: null,
      );
      final json = cleared.toJson();
      for (final key in [
        'last_fired_at',
        'contact_id',
        'prompt',
        'reach_out_kind',
        'cached_content',
        'context_snapshot',
        'context_last_user_message_id',
        'context_last_user_message_at',
        'prepared_at',
        'expire_reason',
      ]) {
        expect(json[key], isNull, reason: key);
      }
      expect(cleared.conversationId, 'c');
      expect(cleared.delayMinutes, 0);
    },
  );

  test('only ordinary automatic triggers expire more than two hours late', () {
    final automatic = trigger.copyWith(
      manual: false,
      source: TriggerSource.aiScheduler,
    );
    bool expires(AutoReplyTrigger item, DateTime now) => item.shouldExpire(
      currentLastUserMessageId: 'u',
      currentLastUserMessageAt: at,
      isChatActive: false,
      now: now,
    );
    final deadline = at.add(const Duration(hours: 2));
    final overdue = deadline.add(const Duration(seconds: 1));
    expect(expires(automatic, deadline), isFalse);
    expect(expires(automatic, overdue), isTrue);
    expect(expires(trigger, overdue), isFalse);
    expect(
      expires(
        automatic.copyWith(priority: AutoReplyTriggerPriority.high),
        overdue,
      ),
      isFalse,
    );
    expect(
      automatic.getExpireReason(
        currentLastUserMessageId: 'u',
        currentLastUserMessageAt: at,
        isChatActive: false,
        now: overdue,
      ),
      '已错过计划发送时段',
    );
  });

  test('overdue time survives rescheduling for current and legacy plans', () {
    final retryAt = at.add(const Duration(hours: 2, minutes: 1));
    final rescheduled = trigger.copyWith(
      source: TriggerSource.aiScheduler,
      manual: false,
      nextFireAt: retryAt,
    );
    final legacy = AutoReplyTrigger.fromJson(rescheduled.toJson());
    final current = AutoReplyTrigger.fromJson({
      ...rescheduled.toJson(),
      'planned_fire_at': at.toIso8601String(),
      'prepared_at': retryAt.toIso8601String(),
    });
    expect(legacy.isOverdue(retryAt), isTrue);
    expect(current.isOverdue(retryAt), isTrue);
    expect(current.copyWith(nextFireAt: retryAt).plannedFireAt, at);
    expect(AutoReplyTrigger.fromJson(current.toJson()).plannedFireAt, at);
    expect(current.copyWith(plannedFireAt: null).isOverdue(retryAt), isFalse);
    expect(
      legacy.copyWith(source: TriggerSource.systemPreset).isOverdue(retryAt),
      isFalse,
    );
  });

  test('reach-out kind round-trips and remains optional for legacy rows', () {
    expect(
      AutoReplyTrigger.fromJson(trigger.toJson()).reachOutKind,
      'check_in',
    );
    final legacy = trigger.toJson()..remove('reach_out_kind');
    expect(AutoReplyTrigger.fromJson(legacy).reachOutKind, isNull);
  });

  test('shouldFire leaves all quiet-hours policy to the configured gate', () {
    expect(trigger.shouldFire(at), isTrue);
    expect(trigger.shouldFire(at, allowNightOverride: true), isTrue);
    expect(
      trigger.copyWith(status: AutoReplyTriggerStatus.paused).shouldFire(at),
      isFalse,
    );
    expect(
      trigger
          .copyWith(nextFireAt: at.add(const Duration(minutes: 1)))
          .shouldFire(at),
      isFalse,
    );
  });
}
