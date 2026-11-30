import '../domain/proactive_action.dart';

export '../domain/proactive_action.dart' show ProactiveAction;

/// 触发器类型
enum AutoReplyTriggerType { delay, fixed }

/// 触发器状态（7个状态）
/// 状态机：created → prepared/pending → fired/expired
///         任意活跃状态 → paused → pending
///         任意状态 → deleted
/// 说明：预生成在创建触发器前同步完成（preview 工具流），不存在
/// 独立的 preparing 中间态；有 cachedContent 即 prepared，否则 pending。
enum AutoReplyTriggerStatus {
  /// 刚创建，准备开始预生成
  created,

  /// 已预生成内容，等待触发
  prepared,

  /// 等待触发（无需预生成，或预生成失败但仍可触发）
  pending,

  /// 已触发发送
  fired,

  /// 已过期/作废
  expired,

  /// 已暂停（用户手动暂停）
  paused,

  /// 已删除
  deleted,
}

/// 触发器优先级
enum AutoReplyTriggerPriority {
  /// 高优先级：用户明确设置的提醒，无论如何都会触发
  high,

  /// 中优先级：AI 管家自动创建的普通关怀，用户发新消息后作废
  medium,

  /// 低优先级：情感性消息，用户发新消息后作废
  low,
}

/// 触发器创建来源
enum TriggerSource {
  /// 用户通过 UI 手动创建
  userManual,

  /// 用户通过对话要求 AI 创建（如"明天叫我起床"）
  userRequest,

  /// AI 管家自动分析创建
  aiScheduler,

  /// 系统预设（如每日问候）
  systemPreset,
}

/// 自动回复触发器
class AutoReplyTrigger {
  static const maxAutoTriggerOverdue = Duration(hours: 2);
  static const missedFireWindowReason = '已错过计划发送时段';

  final String id;
  final String title;
  final AutoReplyTriggerType type;
  final AutoReplyTriggerStatus status;
  final DateTime createdAt;
  final DateTime nextFireAt;

  /// 原定发送时间，不随重试或免打扰改期。
  final DateTime? plannedFireAt;
  final bool allowNight;
  final bool requireExact;
  final int delayMinutes;
  final bool manual;
  final DateTime? lastFiredAt;
  final String? contactId; // 指定联系人ID（兼容旧数据）
  final String? prompt; // 唤醒提示词
  final String? reachOutKind;
  final AutoReplyTriggerPriority priority;
  final String? cachedContent; // 预生成的消息内容

  // ===== 新增字段 =====

  /// 上下文快照：创建时的对话历史（JSON 字符串）
  /// 用于预生成内容时提供上下文
  final String? contextSnapshot;

  /// 创建时"最后一条用户消息"的 ID
  /// 用于作废判断：只关心 user role 的消息
  final String? contextLastUserMessageId;

  /// 创建时"最后一条用户消息"的时间
  /// 用于作废判断的退化方案
  final DateTime? contextLastUserMessageAt;

  /// 预生成时间
  /// 用于判断预生成内容是否过时
  final DateTime? preparedAt;

  /// 创建来源
  final TriggerSource source;

  /// 关联的会话 ID（必填）
  final String conversationId;

  /// 过期原因（如果状态是 expired）
  final String? expireReason;

  /// 到点后做什么：发消息，或打电话（[cachedContent] 为开场白）。
  final ProactiveAction action;

  const AutoReplyTrigger({
    required this.id,
    required this.title,
    required this.type,
    required this.status,
    required this.createdAt,
    required this.nextFireAt,
    this.plannedFireAt,
    required this.allowNight,
    required this.requireExact,
    required this.delayMinutes,
    required this.manual,
    required this.conversationId,
    this.lastFiredAt,
    this.contactId,
    this.prompt,
    this.reachOutKind,
    this.priority = AutoReplyTriggerPriority.medium,
    this.cachedContent,
    this.contextSnapshot,
    this.contextLastUserMessageId,
    this.contextLastUserMessageAt,
    this.preparedAt,
    this.source = TriggerSource.userManual,
    this.expireReason,
    this.action = ProactiveAction.sendMessage,
  });

  /// 是否处于活跃状态（可能触发）
  bool get isActive =>
      status == AutoReplyTriggerStatus.created ||
      status == AutoReplyTriggerStatus.prepared ||
      status == AutoReplyTriggerStatus.pending;

  /// 是否已预生成内容
  bool get hasCachedContent =>
      cachedContent != null && cachedContent!.isNotEmpty;

  /// 是否应该触发
  bool shouldFire(DateTime now, {bool allowNightOverride = false}) {
    if (!isActive) return false;

    return !nextFireAt.isAfter(now);
  }

  DateTime get effectivePlannedFireAt =>
      plannedFireAt ??
      (source == TriggerSource.aiScheduler && preparedAt != null
          ? preparedAt!
          : nextFireAt);

  bool isOverdue(DateTime now) =>
      !manual &&
      priority != AutoReplyTriggerPriority.high &&
      now.difference(effectivePlannedFireAt) > maxAutoTriggerOverdue;

  /// 检查是否应该作废
  /// [currentLastUserMessageId]/[currentLastUserMessageAt] 当前对话里"最后一条用户消息"的标记
  /// [isChatActive] 用户是否正在聊天界面
  bool shouldExpire({
    required String? currentLastUserMessageId,
    required DateTime? currentLastUserMessageAt,
    required bool isChatActive,
    DateTime? now,
  }) {
    if (isOverdue(now ?? DateTime.now())) return true;
    if (manual) {
      return false;
    }

    final hasNewUserMessage = _checkHasNewUserMessage(
      currentLastUserMessageId: currentLastUserMessageId,
      currentLastUserMessageAt: currentLastUserMessageAt,
    );

    switch (priority) {
      case AutoReplyTriggerPriority.high:
        // 高优先级：不作废
        return false;

      case AutoReplyTriggerPriority.medium:
        // 中优先级：用户发了新消息就作废
        return hasNewUserMessage;

      case AutoReplyTriggerPriority.low:
        // 低优先级只因新的用户消息作废；打开目标聊天页时仍应投递到会话。
        return hasNewUserMessage;
    }
  }

  /// 检查用户是否发了新消息
  bool _checkHasNewUserMessage({
    required String? currentLastUserMessageId,
    required DateTime? currentLastUserMessageAt,
  }) {
    // 1) 创建时没有用户消息，但现在有了 → 说明用户发过新消息
    final hadNoUserMessageAtCreate =
        contextLastUserMessageId == null && contextLastUserMessageAt == null;
    final hasUserMessageNow =
        currentLastUserMessageId != null || currentLastUserMessageAt != null;
    if (hadNoUserMessageAtCreate && hasUserMessageNow) return true;

    // 原有用户消息消失（清空会话）同样使自动触发器失效。
    if (contextLastUserMessageId != null && currentLastUserMessageId == null) {
      return true;
    }

    // 2) 优先用 ID 判断（最稳）
    if (contextLastUserMessageId != null && currentLastUserMessageId != null) {
      return currentLastUserMessageId != contextLastUserMessageId;
    }

    // 3) 退化用时间判断（兼容：某些场景拿不到稳定 ID）
    if (contextLastUserMessageAt != null && currentLastUserMessageAt != null) {
      return currentLastUserMessageAt.isAfter(contextLastUserMessageAt!);
    }

    return false;
  }

  /// 获取作废原因描述
  String getExpireReason({
    required String? currentLastUserMessageId,
    required DateTime? currentLastUserMessageAt,
    required bool isChatActive,
    DateTime? now,
  }) {
    if (isOverdue(now ?? DateTime.now())) return missedFireWindowReason;
    final hasNewUserMessage = _checkHasNewUserMessage(
      currentLastUserMessageId: currentLastUserMessageId,
      currentLastUserMessageAt: currentLastUserMessageAt,
    );

    if (hasNewUserMessage) return '用户在触发前发了新消息';
    return '未知原因';
  }

  AutoReplyTrigger copyWith({
    String? id,
    String? title,
    AutoReplyTriggerType? type,
    AutoReplyTriggerStatus? status,
    DateTime? createdAt,
    DateTime? nextFireAt,
    Object? plannedFireAt = _unset,
    bool? allowNight,
    bool? requireExact,
    int? delayMinutes,
    bool? manual,
    Object? lastFiredAt = _unset,
    Object? contactId = _unset,
    Object? prompt = _unset,
    Object? reachOutKind = _unset,
    AutoReplyTriggerPriority? priority,
    Object? cachedContent = _unset,
    Object? contextSnapshot = _unset,
    Object? contextLastUserMessageId = _unset,
    Object? contextLastUserMessageAt = _unset,
    Object? preparedAt = _unset,
    TriggerSource? source,
    String? conversationId,
    Object? expireReason = _unset,
    ProactiveAction? action,
  }) {
    return AutoReplyTrigger(
      id: id ?? this.id,
      title: title ?? this.title,
      type: type ?? this.type,
      status: status ?? this.status,
      createdAt: createdAt ?? this.createdAt,
      nextFireAt: nextFireAt ?? this.nextFireAt,
      plannedFireAt: identical(plannedFireAt, _unset)
          ? this.plannedFireAt
          : plannedFireAt as DateTime?,
      allowNight: allowNight ?? this.allowNight,
      requireExact: requireExact ?? this.requireExact,
      delayMinutes: delayMinutes ?? this.delayMinutes,
      manual: manual ?? this.manual,
      lastFiredAt: identical(lastFiredAt, _unset) ? this.lastFiredAt : lastFiredAt as DateTime?,
      contactId: identical(contactId, _unset) ? this.contactId : contactId as String?,
      prompt: identical(prompt, _unset) ? this.prompt : prompt as String?,
      reachOutKind: identical(reachOutKind, _unset)
          ? this.reachOutKind
          : reachOutKind as String?,
      priority: priority ?? this.priority,
      cachedContent: identical(cachedContent, _unset) ? this.cachedContent : cachedContent as String?,
      contextSnapshot: identical(contextSnapshot, _unset) ? this.contextSnapshot : contextSnapshot as String?,
      contextLastUserMessageId: identical(contextLastUserMessageId, _unset) ? this.contextLastUserMessageId : contextLastUserMessageId as String?,
      contextLastUserMessageAt: identical(contextLastUserMessageAt, _unset) ? this.contextLastUserMessageAt : contextLastUserMessageAt as DateTime?,
      preparedAt: identical(preparedAt, _unset) ? this.preparedAt : preparedAt as DateTime?,
      source: source ?? this.source,
      conversationId: conversationId ?? this.conversationId,
      expireReason: identical(expireReason, _unset) ? this.expireReason : expireReason as String?,
      action: action ?? this.action,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'title': title,
      'type': type.name,
      'status': status.name,
      'created_at': createdAt.toIso8601String(),
      'next_fire_at': nextFireAt.toIso8601String(),
      'planned_fire_at': plannedFireAt?.toIso8601String(),
      'allow_night': allowNight,
      'require_exact': requireExact,
      'delay_minutes': delayMinutes,
      'manual': manual,
      'last_fired_at': lastFiredAt?.toIso8601String(),
      'contact_id': contactId,
      'prompt': prompt,
      'reach_out_kind': reachOutKind,
      'priority': priority.name,
      'cached_content': cachedContent,
      'context_snapshot': contextSnapshot,
      'context_last_user_message_id': contextLastUserMessageId,
      'context_last_user_message_at':
          contextLastUserMessageAt?.toIso8601String(),
      'prepared_at': preparedAt?.toIso8601String(),
      'source': source.name,
      'conversation_id': conversationId,
      'expire_reason': expireReason,
      if (action != ProactiveAction.sendMessage) 'action': action.id,
    };
  }

  factory AutoReplyTrigger.fromJson(Map<String, dynamic> json) {
    DateTime? parseNullable(String? value) =>
        value != null ? DateTime.tryParse(value)?.toLocal() : null;
    DateTime parse(String? value) => value != null
        ? (DateTime.tryParse(value)?.toLocal() ?? DateTime.now())
        : DateTime.now();

    // 旧数据迁移：conversationId 优先用新字段，否则用 contactId，最后兜底空字符串
    final conversationId = (json['conversation_id'] as String?) ??
        (json['contact_id'] as String?) ??
        '';

    return AutoReplyTrigger(
      id: (json['id'] as String?) ?? '',
      title: (json['title'] as String?) ?? '自定义触发',
      type: _parseType(json['type'] as String?),
      status: _parseStatus(json['status'] as String?),
      createdAt: parse(json['created_at'] as String?),
      nextFireAt: parse(json['next_fire_at'] as String?),
      plannedFireAt: parseNullable(json['planned_fire_at'] as String?),
      allowNight: json['allow_night'] != false,
      requireExact: json['require_exact'] == true,
      delayMinutes: (json['delay_minutes'] as num?)?.toInt() ?? 30,
      manual: json['manual'] != false,
      lastFiredAt: parseNullable(json['last_fired_at'] as String?),
      contactId: json['contact_id'] as String?,
      prompt: json['prompt'] as String?,
      reachOutKind: json['reach_out_kind'] as String?,
      priority: _parsePriority(json['priority'] as String?),
      cachedContent: json['cached_content'] as String?,
      contextSnapshot: json['context_snapshot'] as String?,
      contextLastUserMessageId: json['context_last_user_message_id'] as String?,
      contextLastUserMessageAt:
          parseNullable(json['context_last_user_message_at'] as String?),
      preparedAt: parseNullable(json['prepared_at'] as String?),
      source: _parseSource(json['source'] as String?),
      conversationId: conversationId,
      expireReason: json['expire_reason'] as String?,
      action: ProactiveAction.fromId(json['action'] as String?),
    );
  }

  static AutoReplyTriggerType _parseType(String? value) {
    switch (value) {
      case 'fixed':
        return AutoReplyTriggerType.fixed;
      default:
        return AutoReplyTriggerType.delay;
    }
  }

  static AutoReplyTriggerStatus _parseStatus(String? value) {
    switch (value) {
      case 'created':
        return AutoReplyTriggerStatus.created;
      // 旧数据兼容映射：preparing 状态已删除，视为等待触发
      case 'preparing':
        return AutoReplyTriggerStatus.pending;
      case 'prepared':
        return AutoReplyTriggerStatus.prepared;
      case 'pending':
        return AutoReplyTriggerStatus.pending;
      case 'fired':
        return AutoReplyTriggerStatus.fired;
      case 'expired':
        return AutoReplyTriggerStatus.expired;
      case 'paused':
        return AutoReplyTriggerStatus.paused;
      case 'deleted':
        return AutoReplyTriggerStatus.deleted;
      // 旧数据兼容映射
      case 'scheduled':
        return AutoReplyTriggerStatus.pending;
      case 'completed':
        return AutoReplyTriggerStatus.fired;
      default:
        return AutoReplyTriggerStatus.pending;
    }
  }

  static AutoReplyTriggerPriority _parsePriority(String? value) {
    switch (value) {
      case 'high':
        return AutoReplyTriggerPriority.high;
      case 'low':
        return AutoReplyTriggerPriority.low;
      default:
        return AutoReplyTriggerPriority.medium;
    }
  }

  static TriggerSource _parseSource(String? value) {
    switch (value) {
      case 'userRequest':
        return TriggerSource.userRequest;
      case 'aiScheduler':
        return TriggerSource.aiScheduler;
      case 'systemPreset':
        return TriggerSource.systemPreset;
      default:
        return TriggerSource.userManual;
    }
  }
}

enum AutoReplyTriggerEventType {
  created,
  fired,
  deleted,
  paused,
  resumed,
  expired
}

class AutoReplyTriggerEvent {
  final AutoReplyTriggerEventType type;
  final String triggerId;
  final String title;
  final DateTime timestamp;
  final String conversationId;
  final TriggerSource source;
  final String? reason; // 用于 expired 事件

  /// fired 事件：本次发送持有的执行权令牌，派发与收尾都凭它校验。
  final String? claimToken;

  const AutoReplyTriggerEvent({
    required this.type,
    required this.triggerId,
    required this.title,
    required this.timestamp,
    required this.conversationId,
    required this.source,
    this.reason,
    this.claimToken,
  });
}

enum AutoReplyTriggerLogCategory {
  wakeup,
  analyzer,
  trigger,
  agent,
  delivery,
  background,
}

enum AutoReplyTriggerLogLevel {
  info,
  warning,
  error,
}

class AutoReplyTriggerLog {
  final String id;
  final AutoReplyTriggerLogCategory category;
  final String event;
  final String message;
  final DateTime occurredAt;
  final String? triggerId;
  final String? title;
  final String? conversationId;
  final TriggerSource? source;
  final bool? success;
  final AutoReplyTriggerLogLevel level;
  final Map<String, dynamic> metadata;

  const AutoReplyTriggerLog({
    required this.id,
    required this.category,
    required this.event,
    required this.message,
    required this.occurredAt,
    this.triggerId,
    this.title,
    this.conversationId,
    this.source,
    this.success,
    this.level = AutoReplyTriggerLogLevel.info,
    this.metadata = const <String, dynamic>{},
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'category': category.name,
        'event': event,
        'message': message,
        'occurred_at': occurredAt.toIso8601String(),
        'trigger_id': triggerId,
        'title': title,
        'conversation_id': conversationId,
        'source': source?.name,
        'success': success,
        'level': level.name,
        'metadata': metadata,
      };

  factory AutoReplyTriggerLog.fromJson(Map<String, dynamic> json) {
    DateTime parseDateTime(String? rawValue) =>
        DateTime.tryParse(rawValue ?? '')?.toLocal() ?? DateTime.now();

    final hasStructuredFields = json.containsKey('category') ||
        json.containsKey('event') ||
        json.containsKey('message') ||
        json.containsKey('occurred_at');
    if (!hasStructuredFields) {
      final legacySuccess = json['success'] != false;
      final legacyTitle = (json['title'] as String?) ?? '';
      return AutoReplyTriggerLog(
        id: (json['id'] as String?) ?? '',
        category: AutoReplyTriggerLogCategory.delivery,
        event: legacySuccess
            ? 'legacy_delivery_success'
            : 'legacy_delivery_failed',
        message:
            legacySuccess ? '触发器发送成功：$legacyTitle' : '触发器发送失败：$legacyTitle',
        occurredAt: parseDateTime(json['fired_at'] as String?),
        triggerId: json['trigger_id'] as String?,
        title: legacyTitle,
        success: legacySuccess,
        metadata: const <String, dynamic>{
          'migrated_from_legacy_log': true,
        },
      );
    }

    final rawMetadata = json['metadata'];
    final metadata = rawMetadata is Map
        ? Map<String, dynamic>.from(rawMetadata.cast<String, dynamic>())
        : const <String, dynamic>{};
    return AutoReplyTriggerLog(
      id: (json['id'] as String?) ?? '',
      category: _parseLogCategory(json['category'] as String?),
      event: (json['event'] as String?) ?? 'unknown',
      message: (json['message'] as String?) ?? '',
      occurredAt: parseDateTime(json['occurred_at'] as String?),
      triggerId: json['trigger_id'] as String?,
      title: json['title'] as String?,
      conversationId: json['conversation_id'] as String?,
      source: _parseLogSource(json['source'] as String?),
      success: json['success'] as bool?,
      level: _parseLogLevel(json['level'] as String?),
      metadata: metadata,
    );
  }

  static AutoReplyTriggerLogCategory _parseLogCategory(String? value) {
    switch (value) {
      case 'wakeup':
        return AutoReplyTriggerLogCategory.wakeup;
      case 'analyzer':
        return AutoReplyTriggerLogCategory.analyzer;
      case 'trigger':
        return AutoReplyTriggerLogCategory.trigger;
      case 'agent':
        return AutoReplyTriggerLogCategory.agent;
      case 'delivery':
        return AutoReplyTriggerLogCategory.delivery;
      case 'background':
        return AutoReplyTriggerLogCategory.background;
      default:
        return AutoReplyTriggerLogCategory.trigger;
    }
  }

  static AutoReplyTriggerLogLevel _parseLogLevel(String? value) {
    switch (value) {
      case 'warning':
        return AutoReplyTriggerLogLevel.warning;
      case 'error':
        return AutoReplyTriggerLogLevel.error;
      default:
        return AutoReplyTriggerLogLevel.info;
    }
  }

  static TriggerSource? _parseLogSource(String? value) {
    if (value == null || value.trim().isEmpty) {
      return null;
    }
    return AutoReplyTrigger._parseSource(value);
  }
}

const Object _unset = Object();
