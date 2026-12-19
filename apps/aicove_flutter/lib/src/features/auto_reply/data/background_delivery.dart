import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/database/converters/database_converters.dart';
import '../../../core/database/database.dart';
import '../../../core/database/repositories/repositories.dart';
import '../../observability/model_request_ledger.dart';
import 'auto_reply_trigger.dart';
import 'auto_reply_trigger_storage.dart';
import 'proactive_owner_device.dart';

/// Local write-ahead record. Its Message is only an in-memory input to the
/// snapshot builder; no replicated row exists until the final transaction.
class BackgroundDeliveryDraft {
  const BackgroundDeliveryDraft({
    required this.row,
    required this.triggerId,
    required this.displayText,
    this.notificationTitle,
  });

  final Message row;
  final String triggerId;
  final String displayText;
  final String? notificationTitle;

  static const prefix = 'local.bg_pending_delivery.';
  String get key => '$prefix${row.id}';

  static Future<bool> exists(String id) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs.containsKey('$prefix$id');
  }

  Future<void> save(SharedPreferences prefs) async {
    final saved = await prefs.setString(
      key,
      jsonEncode({
        'messageId': row.id,
        'conversationId': row.conversationId,
        'triggerId': triggerId,
        'createdAt': row.createdAt,
        'rawText': row.content,
        'displayText': displayText,
        'rawPayload': jsonDecode(row.rawPayload!),
        if (notificationTitle != null) 'notificationTitle': notificationTitle,
      }),
    );
    if (!saved) throw StateError('Failed to persist background delivery');
  }

  factory BackgroundDeliveryDraft.decode(String encoded) {
    final data = jsonDecode(encoded) as Map<String, dynamic>;
    return BackgroundDeliveryDraft(
      row: Message(
        id: data['messageId'] as String,
        conversationId: data['conversationId'] as String,
        role: 'assistant',
        status: 'sent',
        summarized: false,
        createdAt: data['createdAt'] as int,
        content: data['rawText'] as String,
        rawPayload: jsonEncode(data['rawPayload']),
      ),
      triggerId: data['triggerId'] as String,
      displayText: data['displayText'] as String,
      notificationTitle: data['notificationTitle'] as String?,
    );
  }

  Future<bool> isCurrent(AppDatabase db) async =>
      await backgroundDeliveryInvalidReason(
        db,
        conversationId: row.conversationId,
        triggerId: triggerId,
        claimed: true,
      ) ==
      null;
}

Future<String?> backgroundDeliveryInvalidReason(
  AppDatabase db, {
  required String conversationId,
  required String triggerId,
  bool claimed = false,
}) async {
  final conversation = await ConversationRepository(db).getById(conversationId);
  if (conversation == null || conversation.deletedAt != null) {
    return 'conversation_deleted';
  }
  if (!(await ProactiveOwnership.load()).owns(conversationId) ||
      (await ModelRequestLedger.instance.activeRemoteRunsForConversation(
        conversationId,
      )).isNotEmpty) {
    return 'other_device';
  }
  if (triggerId.isEmpty) return null; // Legacy tasks have no trigger snapshot.
  final trigger = (await AutoReplyTriggerStorage().loadTriggers(strict: true))
      .where(
        (item) => item.id == triggerId && item.conversationId == conversationId,
      )
      .firstOrNull;
  if (trigger == null || !trigger.isActive) return 'trigger_inactive';
  if (trigger.source == TriggerSource.aiScheduler &&
      !ConversationConverter.fromDb(conversation).allowsPlugin('trigger')) {
    return 'trigger_plugin_disabled';
  }
  // The fire window gates admission, not completion. Context changes still
  // invalidate an already claimed message, including after a process restart.
  final now = claimed ? trigger.effectivePlannedFireAt : DateTime.now();
  if (trigger.isOverdue(now)) return AutoReplyTrigger.missedFireWindowReason;
  final latestUser =
      await (db.select(db.messages)
            ..where(
              (row) =>
                  row.conversationId.equals(conversationId) &
                  row.role.equals('user') &
                  row.deletedAt.isNull() &
                  row.replacedBy.isNull(),
            )
            ..orderBy([
              (row) => OrderingTerm.desc(row.createdAt),
              (row) => OrderingTerm.desc(row.id),
            ])
            ..limit(1))
          .getSingleOrNull();
  return trigger.shouldExpire(
        currentLastUserMessageId: latestUser?.id,
        currentLastUserMessageAt: latestUser == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(latestUser.createdAt),
        isChatActive: false,
        now: now,
      )
      ? 'trigger_context_expired'
      : null;
}
