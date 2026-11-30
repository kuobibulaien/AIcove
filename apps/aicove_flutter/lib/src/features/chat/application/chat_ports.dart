library;

import 'dart:async';

import '../../../core/app_logger.dart' show TraceLogger;
import '../../auto_reply/data/auto_reply_agent_helpers.dart';
import '../../auto_reply/data/context_analyzer.dart';
import '../../auto_reply/data/proactive_reply_generator.dart';
import '../../auto_reply/domain/proactive_decision.dart';
import '../../plugins/prompts/plugin_prompts.dart';
import '../../observability/trace_models.dart' show TraceContext;
import '../../settings/app_settings.dart';
import '../domain/chat_context_preview.dart';
import '../domain/conversation.dart';
import '../domain/message.dart';
import '../domain/chat_timeline_deletion.dart';
import '../services/chat_types.dart'
    show ApiCallResult, ApiConfig, AssistantMessageBuildResult;

import '../services/chat_history_store.dart';
import 'regenerate_guidance.dart';

export '../../plugins/prompts/plugin_prompts.dart' show pluginPromptsProvider;
export '../domain/chat_timeline_deletion.dart';
export 'chat_page_conversation_actions.dart'
    show chatPageConversationActionsProvider;

abstract interface class ChatHistoryPort {
  Future<void> executeTimelineDeletePlan(
    String conversationId,
    ChatTimelineDeletePlan plan,
  );

  Future<List<Message>> loadRawMessages(String conversationId);

  /// Restore interrupted user sends before opening a conversation timeline.
  /// [isActiveSend] must read live process state, not a captured UI snapshot.
  Future<void> recoverInterruptedUserMessages(
    String conversationId, {
    required bool Function(String messageId) isActiveSend,
  });

  Future<void> markMessageStatus({
    required String conversationId,
    required String messageId,
    required String status,
  });

  Future<void> appendAssistantRawMessage({
    required String conversationId,
    required String userMessageId,
    required Message rawMessage,
    required List<Message> projectedMessages,
    required String lastMessagePreview,
    bool updateShortWindow = true,
    bool updateSummary = true,
    FutureOr<bool> Function()? shouldCommit,
  });

  Future<void> softDeleteMessages(
    String conversationId,
    List<String> messageIds, {
    bool clearContextStartIfDeleted = false,
    bool shiftContextStartIfDeleted = false,
  });

  Future<void> truncateFromMessage({
    required String conversationId,
    required String fromMessageId,
  });

  Future<Future<void> Function()> prepareTruncateFromMessage({
    required String conversationId,
    required String fromMessageId,
  });

  /// 准备删除锚点之后的消息；调用返回的回调才真正删除。
  Future<Future<void> Function()> prepareTruncateAfterMessage({
    required String conversationId,
    required String anchorMessageId,
  });
}

/// 只读查看联系人发给模型的完整上下文。
abstract interface class ChatContextPreviewPort {
  Future<ChatContextPreview> preview(Conversation conversation);
}

abstract interface class ChatSendPort {
  Message createUserMessage({
    required String? text,
    required String? imagePath,
  });

  Future<Message> createUserFileMessage({
    required String filePath,
    String? text,
  });

  Future<void> addUserMessage({
    required String convId,
    required Message userMsg,
    required String displayText,
  });

  Future<List<Message>> loadConversationMessagesFromStore({
    required Conversation conv,
    Message? ensureTailMessage,
  });

  Future<List<Message>> prepareHistoryFromStore({
    required Conversation conv,
    required Message userMsg,
  });

  List<String> buildImageSendModelRefs(AppSettings settings);

  Future<ApiConfig> prepareApiConfig({
    required Conversation conv,
    required List<Message> history,
    required String? userText,
    TraceLogger? trace,
    String? overrideModel,
    String? conversationId,
    TraceContext? traceContext,
    DateTime? requestTime,
    bool forceInlineImageRoute = false,
  });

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
  });

  Future<ApiCallResult> processAssistantReplyWithPlugins({
    required Conversation conv,
    required String rawReplyText,
  });

  AssistantMessageBuildResult buildAssistantMessages({
    required ApiCallResult apiResult,
    required AppSettings settings,
  });

  Future<void> markUserMessageFailed({
    required String convId,
    required String userMsgId,
  });
}

/// Assembles a proactive request for an earlier point in the raw timeline.
extension ProactiveRegenerationConfig on ChatSendPort {
  Future<({ApiConfig config, String reminder, String kind})>
  prepareProactiveRegeneration({
    required Conversation conv,
    required List<Message> rawMessages,
    required int targetIndex,
    required AppSettings settings,
    required Future<PluginPrompts> Function() loadPrompts,
    String? guidance,
  }) async {
    final now = DateTime.now();
    final target = rawMessages[targetIndex];
    final previousUser = rawMessages
        .take(targetIndex)
        .lastWhere((message) => message.role == 'user', orElse: () => target);
    final kind =
        ProactiveReachOutKind.fromLabel(
          target.rawPayload?['proactiveKind']?.toString(),
        ) ??
        ProactiveReachOutKind.continueChat;
    final pluginPrompts = await loadPrompts();
    var reminder = ContextAnalyzer.buildReachOutReminder(
      kind: kind,
      fireAt: now,
      lastUserAt: previousUser.createdAt,
      reminderTemplate: pluginPrompts.of(
        PluginPromptSlot.proactiveReachOutReminder,
      ),
    );
    final history = ChatHistoryStore.canonicalContextWindow(
      allMessages: rawMessages,
      contextStartId: conv.contextStartMessageId,
      limit: ProactiveReplyGenerator.contextWindow,
      endBefore: targetIndex,
    );
    final config = await prepareApiConfig(
      conv: conv,
      history: history,
      userText: reminder,
      overrideModel: resolveAutoReplyAgentModelRef(settings, conv),
      conversationId: conv.id,
      requestTime: now,
      forceInlineImageRoute: true,
    );
    if (!reminder.contains('<image>') &&
        config.messages.any(
          (message) =>
              message['role'] == 'system' &&
              (message['content'] ?? '').toString().contains('<image>'),
        )) {
      reminder += '\n${pluginPrompts.of(PluginPromptSlot.proactiveImageHint)}';
    }
    if (normalizeRegenerateGuidance(guidance) case final note?) {
      reminder += '\n\n【本次回复要求】$note\n（请直接体现在回复中，不要提及这条要求）';
    }
    return (
      config: disableNativeToolCallsForAutoReplyGeneration(
        appendAutoReplyReminderAsLastUser(config, reminder),
      ),
      reminder: reminder,
      kind: kind.label,
    );
  }
}
