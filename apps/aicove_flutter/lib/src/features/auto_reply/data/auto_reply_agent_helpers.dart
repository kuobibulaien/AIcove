import '../../../core/services/system_reminder_service.dart';
import '../../chat/domain/message.dart';
import '../../chat/services/chat_send_service.dart';
import '../../chat/application/conversation_model.dart';
import '../../chat/domain/conversation.dart';
import '../../settings/app_settings.dart';

const SystemReminderService _systemReminderService = SystemReminderService();

/// 普通触发器直接发送预生成文案的保鲜期，过期后优先即时生成。
const Duration autoReplyCachedContentMaxAge = Duration(minutes: 60);

/// AI 调度文案以计划时刻为准，超过保鲜期后不得作为发送兜底。
const Duration autoReplyScheduledCachedContentMaxAge = Duration(minutes: 15);

/// 判断预生成缓存在 [now] 时刻是否仍然新鲜（可直接发送）。
bool isCachedAutoReplyContentFresh({
  required DateTime? preparedAt,
  required DateTime now,
  Duration maxAge = autoReplyCachedContentMaxAge,
}) {
  if (preparedAt == null) return false;
  final age = now.difference(preparedAt);
  if (age.isNegative) return true;
  return age <= maxAge;
}

/// 主动回复用目标会话自己的聊天模型（会话选过的 > 默认队列首位）。
String resolveAutoReplyAgentModelRef(
  AppSettings settings,
  Conversation conversation,
) =>
    conversationPrimaryModel(settings, conversation);

/// Ordered chat-model candidates for silent proactive failover.
List<String> resolveAutoReplyAgentModelCandidates(
  AppSettings settings,
  Conversation conversation,
) {
  final candidates = conversationChatModels(
    settings,
    conversation,
  ).toSet().toList();
  return candidates.isEmpty ? <String>[settings.defaultModelName] : candidates;
}

List<Message> buildAutoReplyAgentContextMessages({
  required List<Message> messages,
  required String? systemReminder,
}) {
  final normalized = <Message>[
    for (final message in messages) message,
  ];
  final trimmedReminder = systemReminder?.trim() ?? '';
  if (trimmedReminder.isEmpty) {
    return normalized;
  }

  final reminderMessage = Message.text(
    id: 'system_reminder_${DateTime.now().millisecondsSinceEpoch}',
    role: 'user',
    content: _systemReminderService.wrapReminderContent(trimmedReminder),
    createdAt: _resolveReminderMessageTime(normalized),
  );

  normalized.add(reminderMessage);
  return normalized;
}

DateTime _resolveReminderMessageTime(List<Message> messages) {
  final now = DateTime.now();
  if (messages.isEmpty) return now;
  final lastCreatedAt = messages.last.createdAt;
  if (now.isAfter(lastCreatedAt)) return now;
  return lastCreatedAt.add(const Duration(milliseconds: 1));
}

/// Proactive generation keeps raw text; response plugins belong to delivery.
ApiConfig disableNativeToolCallsForAutoReplyGeneration(
  ApiConfig config, {
  double defaultTemperature = 0.7,
}) {
  return config.copyWith(
    clearTools: true,
    responseProcessors: const [],
    modelTemperature: config.modelTemperature ?? defaultTemperature,
  );
}

// ApiCallResult already defaults omitted raw text for legacy callers. An
// explicitly empty raw reply must not resurrect display-only text or tags.
String selectCacheableAutoReplyText(ApiCallResult result) =>
    result.rawReplyText.trim();

ApiConfig appendAutoReplyReminderAsLastUser(
  ApiConfig config,
  String? reminderContent,
) {
  final trimmedReminder = reminderContent?.trim() ?? '';
  if (trimmedReminder.isEmpty) {
    return config;
  }
  final messagesWithReminder = _systemReminderService.appendReminderAsLastUser(
    messages: config.messages,
    reminderContent: trimmedReminder,
  );
  final normalizedMessages =
      _systemReminderService.ensureReminderSemanticsPrompt(
    messages: messagesWithReminder,
  );
  return config.copyWith(messages: normalizedMessages);
}
