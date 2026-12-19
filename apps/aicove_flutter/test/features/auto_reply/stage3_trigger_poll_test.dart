import 'dart:async';
import 'dart:convert';

import 'package:aicove_flutter/src/features/auto_reply/data/analyzer_scheduler.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/proactive_owner_device.dart';

import 'package:aicove_flutter/src/core/database/database.dart' as db;
import 'package:aicove_flutter/src/core/database/database_provider.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_claim_store.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_trigger.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_trigger_controller.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/auto_reply_trigger_storage.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/proactive_call_ledger.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/conversation_proactive_state_storage.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/conversation_proactive_state.dart';
import 'package:aicove_flutter/src/features/chat/conversation_providers.dart';
import 'package:aicove_flutter/src/features/chat/domain/conversation.dart';
import 'package:aicove_flutter/src/features/settings/app_settings.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:aicove_flutter/src/features/auto_reply/data/background_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Conversations extends ConversationsNotifier {
  @override
  Future<List<Conversation>> build() async => [
    Conversation(
      id: 'c',
      title: 'Role',
      displayName: 'Role',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    ),
  ];
}

class _FlakySettings extends AppSettingsNotifier {
  static int attempts = 0;
  @override
  Future<AppSettings> build() async {
    if (attempts++ == 0) throw StateError('settings temporarily unavailable');
    return mapUiModelsToAppSettings(const {}).copyWith(
      autoReplySettings: const AutoReplySettings(quietHoursEnabled: false),
    );
  }
}

class _Settings extends AppSettingsNotifier {
  _Settings(this.value);
  final AppSettings value;
  @override
  Future<AppSettings> build() async => value;
}

AutoReplyTrigger _trigger(String id, {bool exact = false, bool call = false}) =>
    AutoReplyTrigger(
      id: id,
      title: id,
      type: AutoReplyTriggerType.fixed,
      status: AutoReplyTriggerStatus.pending,
      createdAt: DateTime.now(),
      nextFireAt: DateTime.now().subtract(const Duration(minutes: 20)),
      allowNight: true,
      requireExact: exact,
      delayMinutes: 0,
      manual: true,
      conversationId: 'c',
      action: call ? ProactiveAction.callUser : ProactiveAction.sendMessage,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late db.AppDatabase database;
  late ProviderContainer container;
  late StreamSubscription<AutoReplyTriggerEvent> subscription;
  late List<AutoReplyTriggerEvent> events;

  Future<void> start(AutoReplySettings settings, {bool flaky = false}) async {
    SharedPreferences.setMockInitialValues({});
    database = db.AppDatabase.forTesting(NativeDatabase.memory());
    final now = DateTime.now().millisecondsSinceEpoch;
    await database
        .into(database.conversations)
        .insert(
          db.ConversationsCompanion.insert(
            id: 'c',
            title: 'Role',
            displayName: 'Role',
            createdAt: now,
            updatedAt: now,
          ),
        );
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        conversationsProvider.overrideWith(_Conversations.new),
        appSettingsProvider.overrideWith(() => flaky ? _FlakySettings() : _Settings(
          mapUiModelsToAppSettings(const {}).copyWith(autoReplySettings: settings),
        )),
      ],
    );
    await container.read(conversationsProvider.future);
    await container.read(autoReplyTriggersProvider.future);
    events = [];
    subscription = container
        .read(autoReplyTriggerEventBusProvider)
        .stream
        .listen(events.add);
  }

  tearDown(() async {
    await subscription.cancel();
    container.dispose();
    await database.close();
  });

  Future<void> poll(List<AutoReplyTrigger> triggers) async {
    await AutoReplyTriggerStorage().saveTriggers(triggers);
    final controller = container.read(autoReplyTriggersProvider.notifier);
    await controller.refresh();
    await controller.pollDueTriggersForTest();
    await Future<void>.delayed(Duration.zero);
  }

  test('overnight auto expiration retains the next morning plan', () async {
    final now = DateTime.now();
    String hhmm(DateTime time) =>
        '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
    await start(
      AutoReplySettings(
        quietHoursEnabled: true,
        quietHoursStart: hhmm(now.subtract(const Duration(hours: 1))),
        quietHoursEnd: hhmm(now.add(const Duration(hours: 1))),
      ),
    );
    final stale = _trigger('afternoon').copyWith(
      source: TriggerSource.aiScheduler,
      manual: false,
      allowNight: false,
      nextFireAt: now.subtract(const Duration(hours: 10)),
    );
    final morning = stale.copyWith(
      id: 'morning',
      nextFireAt: now.add(const Duration(hours: 4)),
    );
    final stateStorage = ConversationProactiveStateStorage();
    await stateStorage.saveStates({
      'c': const ConversationProactiveState(
        conversationId: 'c',
        pendingAutoTriggerId: 'afternoon',
      ),
    });
    await AutoReplyTriggerStorage().saveTriggers([stale, morning]);
    final scheduler = container.read(analyzerSchedulerProvider);
    await scheduler.refreshFromStorage();
    await poll([stale, morning]);
    final saved = await AutoReplyTriggerStorage().loadTriggers();
    expect(saved.first.status, AutoReplyTriggerStatus.expired);
    expect(saved.first.expireReason, '已错过计划发送时段');
    expect(saved.last.isActive, isTrue);
    expect(
      events.where((e) => e.type == AutoReplyTriggerEventType.fired),
      isEmpty,
    );
    expect(await database.select(database.messages).get(), isEmpty);
    await scheduler.onAutoTriggerCleared(
      conversationId: 'c',
      triggerId: stale.id,
    );
    expect(
      (await stateStorage.loadStates())['c']?.pendingAutoTriggerId,
      morning.id,
    );
  });

  test('rescheduled auto plans expire using their original times', () async {
    await start(const AutoReplySettings(quietHoursEnabled: false));
    final now = DateTime.now();
    final original = now.subtract(const Duration(hours: 2, minutes: 1));
    final item = _trigger('rescheduled').copyWith(
      source: TriggerSource.aiScheduler,
      manual: false,
      nextFireAt: now,
    );
    await poll([
      AutoReplyTrigger.fromJson({
        ...item.toJson(),
        'planned_fire_at': original.toIso8601String(),
      }),
      item.copyWith(id: 'legacy', preparedAt: original),
    ]);
    final saved = await AutoReplyTriggerStorage().loadTriggers();
    expect(saved, hasLength(2));
    for (final trigger in saved) {
      expect(trigger.status, AutoReplyTriggerStatus.expired);
      expect(trigger.expireReason, AutoReplyTrigger.missedFireWindowReason);
    }
    expect(events.where((e) => e.type == AutoReplyTriggerEventType.fired),
        isEmpty);
    expect(await database.select(database.messages).get(), isEmpty);
  });

  test('retry preserves the initial fire time of a newly created plan', () async {
    await start(const AutoReplySettings(quietHoursEnabled: false));
    final controller = container.read(autoReplyTriggersProvider.notifier);
    final original = DateTime.now().subtract(
      const Duration(hours: 1, minutes: 59, seconds: 30),
    );
    final item = await controller.createTrigger(
      title: 'Retry',
      type: AutoReplyTriggerType.fixed,
      nextFireAt: original,
      allowNight: true,
      requireExact: false,
      delayMinutes: 0,
      conversationId: 'c',
      source: TriggerSource.aiScheduler,
    );
    expect(item.plannedFireAt, original);
    await controller.pollDueTriggersForTest();
    await Future<void>.delayed(Duration.zero);
    final dispatch = events.singleWhere(
      (event) => event.type == AutoReplyTriggerEventType.fired,
    );
    expect(dispatch.claimToken, isNotNull);
    await controller.completeTriggeredSend(
      triggerId: item.id,
      firedAt: dispatch.timestamp,
      success: false,
      retryable: true,
      reason: 'network failure',
      claimToken: dispatch.claimToken,
    );
    final retry = (await AutoReplyTriggerStorage().loadTriggers()).single;
    expect(retry.status, AutoReplyTriggerStatus.pending);
    expect(retry.plannedFireAt, original);
    expect(retry.nextFireAt, isNot(original));
    expect(retry.isOverdue(retry.nextFireAt), isTrue);
  });

  test('only text and local sticker caches register without network', () async {
    await start(const AutoReplySettings(quietHoursEnabled: false));
    const channel = MethodChannel(
      'be.tramckrijte.workmanager/foreground_channel_work_manager',
    );
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return null;
        });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));
    final controller = container.read(autoReplyTriggersProvider.notifier);
    for (final cache in <String?>['ready to deliver', '<sticker tag="开心"/>',
      '<tts>hi</tts>', '<image>sky</image>', null]) {
      await controller.createTrigger(
        title: 'network', type: AutoReplyTriggerType.fixed,
        nextFireAt: DateTime.now().add(const Duration(hours: 1)),
        allowNight: true, requireExact: false, delayMinutes: 0,
        conversationId: 'c', cachedContent: cache,
      );
    }
    final registered = calls.where((call) => call.method == 'registerOneOffTask').toList();
    expect(registered.map((call) => (call.arguments as Map)['networkType']),
        ['not_required', 'not_required', 'connected', 'connected', 'connected']);
    await BackgroundService.scheduleOneOffTask(
      uniqueName: 'default-network', delay: const Duration(hours: 1), inputData: {},
    );
    expect((calls.last.arguments as Map)['networkType'], 'connected');
  });

  test('poll retries after settings loading fails', () async {
    _FlakySettings.attempts = 0;
    await start(const AutoReplySettings(), flaky: true);
    await AutoReplyTriggerStorage().saveTriggers([_trigger('retry-settings')]);
    final controller = container.read(autoReplyTriggersProvider.notifier);
    await controller.refresh();
    await controller.pollDueTriggersForTest();
    container.invalidate(appSettingsProvider);
    await Future<void>.delayed(const Duration(milliseconds: 1600));
    expect(events.where((e) => e.type == AutoReplyTriggerEventType.fired), hasLength(1));
  });

  test('taking ownership on a user message wakes a skipped trigger', () async {
    await start(const AutoReplySettings(quietHoursEnabled: false));
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('aicove.cloud.device_id', 'local');
    await prefs.setString(proactiveOwnerDevicesKey, jsonEncode({
      'c': {'device_id': 'other', 'at_ms': 1},
    }));
    await poll([_trigger('handoff')]);
    expect(events, isEmpty);

    await container.read(analyzerSchedulerProvider).handleUserMessageActivity(
      conversationId: 'c', messageId: 'm', occurredAt: DateTime.now(),
    );
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(events.where((e) => e.type == AutoReplyTriggerEventType.fired),
        hasLength(1));
  });

  test('a future trigger wakes without periodic polling', () async {
    await start(const AutoReplySettings(quietHoursEnabled: false));
    await poll([_trigger('future').copyWith(
      nextFireAt: DateTime.now().add(const Duration(milliseconds: 200)),
    )]);
    expect(events, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(events.where((e) => e.type == AutoReplyTriggerEventType.fired),
        hasLength(1));
  });

  test(
    'multiple due triggers in one tick all dispatch when not in quiet hours',
    () async {
      await start(const AutoReplySettings(quietHoursEnabled: false));
      await poll([_trigger('a'), _trigger('b')]);
      expect(
        events.where((e) => e.type == AutoReplyTriggerEventType.fired),
        hasLength(2),
      );
    },
  );

  test(
    'contact-level quiet hours override global quiet hours per conversation',
    () async {
      await start(
        const AutoReplySettings(
          quietHoursEnabled: true,
          quietHoursStart: '00:00',
          quietHoursEnd: '23:59',
          contactSettings: {
            'c': ContactAutoReplySettings(quietHoursEnabled: false),
          },
        ),
      );
      await poll([_trigger('a').copyWith(allowNight: false)]);
      expect(
        events.where((e) => e.type == AutoReplyTriggerEventType.fired),
        hasLength(1),
      );
    },
  );

  test('manual exact reminder still fires when exact alarms are disabled', () async {
    await start(const AutoReplySettings(
      allowExactAlarm: false, quietHoursEnabled: false,
    ));
    await poll([_trigger('manual-exact', exact: true)]);
    expect(events.where((e) => e.type == AutoReplyTriggerEventType.fired),
        hasLength(1));
  });

  test('an overdue exact reminder is delivered instead of expiring', () async {
    await start(
      const AutoReplySettings(allowExactAlarm: true, quietHoursEnabled: false),
    );
    await poll([_trigger('late', exact: true)]);
    expect(events.single.type, AutoReplyTriggerEventType.fired);
    expect(
      (await AutoReplyTriggerStorage().loadTriggers()).single.isActive,
      isTrue,
    );
  });

  test(
    'confirmed call recovery is delivered even without a message row',
    () async {
      await start(const AutoReplySettings(quietHoursEnabled: false));
      final at = DateTime.now().subtract(const Duration(minutes: 20));
      final claims = AutoReplyClaimStore(database);
      final token = await claims.tryClaim(
        triggerId: 'call',
        claimedBy: 'background',
        now: at,
      );
      await claims.beginDelivery('call', token!, now: at);
      final ledger = ProactiveCallLedger(database);
      await ledger.reserve(
        ProactiveCall(
          triggerId: 'call',
          conversationId: 'c',
          openingLine: 'hello',
          rangAt: at,
          answerUntil: at.add(const Duration(minutes: 1)),
        ),
        now: at,
      );
      await ledger.confirm('call');
      await poll([_trigger('call', call: true).copyWith(
        manual: false, source: TriggerSource.aiScheduler,
      )]);
      expect(
        (await AutoReplyTriggerStorage().loadTriggers()).single.status,
        AutoReplyTriggerStatus.fired,
      );
      expect((await ConversationProactiveStateStorage().loadStates())['c']!
          .unrepliedCount, 1);
    },
  );

  test('a recovered confirmed call settles without blocking the next due trigger', () async {
    await start(const AutoReplySettings(quietHoursEnabled: false));
    final at = DateTime.now().subtract(const Duration(minutes: 20));
    final claims = AutoReplyClaimStore(database);
    final token = await claims.tryClaim(triggerId: 'call', claimedBy: 'background', now: at);
    await claims.beginDelivery('call', token!, now: at);
    final ledger = ProactiveCallLedger(database);
    await ledger.reserve(ProactiveCall(
      triggerId: 'call', conversationId: 'c', openingLine: 'hello',
      rangAt: at, answerUntil: at.add(const Duration(minutes: 1)),
    ), now: at);
    await ledger.confirm('call');
    await poll([_trigger('call', call: true), _trigger('next')]);
    expect(events.where((e) => e.type == AutoReplyTriggerEventType.fired), hasLength(1));
    expect((await AutoReplyTriggerStorage().loadTriggers()).first.status,
        AutoReplyTriggerStatus.fired);
  });
}
