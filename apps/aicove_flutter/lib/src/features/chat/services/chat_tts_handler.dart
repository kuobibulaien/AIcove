/// TTS 与多模态消息交付服务
///
/// 封装 TTS 语音消息的生成与交付逻辑，同时处理表情包等多模态内容的顺序交付。
///
/// 核心方法：`deliverSegmentedMessages()`
/// - 无多模态标签时：直接交付文本消息
/// - 有多模态标签时：按 <tts>/[表情包] 分段，文本直接发，语音生成完再发，表情包直接发
///
/// 更新记录：
/// - 2025-12-31: 从 chat_actions.dart 提取
/// - 2026-01-14: 添加 TTS 失败回退机制
/// - 2026-01-28: 重写为顺序发送模式，移除占位符机制
/// - 2026-02-21: 统一多模态交付，支持表情包按位置顺序发送
library;

import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/message.dart';
import '../id_gen.dart';
import '../../stickers/sticker_library.dart';
import '../../settings/app_settings.dart' show appSettingsProvider;
import '../../plugins/domain/plugin.dart';
import '../../plugins/plugin_providers.dart';
import '../../plugins/tts/tts_player_manager.dart';
import '../../plugins/tts/voice_request.dart';
import '../../../core/models/message_block.dart';
import '../../../core/models/block_status.dart';
import '../../content_tags/domain/content_tag_scanner.dart';
import '../../plugins/plugin_content_tags.dart';
import '../../plugins/image/image_plugin.dart';
import '../../../core/api/request_control.dart';
import '../../../core/app_logger.dart';
import '../../observability/frontend_diagnostics_provider.dart';
import '../../../core/services/android_keep_alive_manager.dart';
import 'chat_message_processor.dart';
import 'chat_message_projection_codec.dart';
import 'chat_history_store.dart';
import 'chat_deferred_image_delivery.dart';
import 'chat_multimodal_delivery_planner.dart';
import 'chat_pending_tts_resolver.dart';
import 'chat_send_service.dart';
import 'chat_types.dart';
import 'tts_fallback_notification.dart';

// 重新导出 TTS 失败通知服务，方便外部使用
export 'tts_fallback_notification.dart'
    show
        TtsFallbackNotificationService,
        ttsFallbackNotificationServiceProvider,
        TtsFallbackNotificationListener;

/// TTS 失败回退通知回调类型
typedef TtsFallbackNotifier = void Function(String reason);

int resolveInsertSlotByChars({
  required List<int> textChunkLengths,
  required int textCharsBefore,
}) {
  if (textChunkLengths.isEmpty) return 0;
  if (textCharsBefore <= 0) return 0;

  var cumulative = 0;
  for (var i = 0; i < textChunkLengths.length; i++) {
    final len = textChunkLengths[i] < 0 ? 0 : textChunkLengths[i];
    cumulative += len;
    if (textCharsBefore <= cumulative) {
      return i + 1;
    }
  }
  return textChunkLengths.length;
}

int resolveSupplementInsertSlot({
  required List<int> textChunkLengths,
  required int textCharsBefore,
  bool forceAppendToTail = false,
}) {
  if (forceAppendToTail) {
    return textChunkLengths.length;
  }
  return resolveInsertSlotByChars(
    textChunkLengths: textChunkLengths,
    textCharsBefore: textCharsBefore,
  );
}

int _normalizedTextLength(String text) =>
    text.replaceAll(RegExp(r'\s+'), '').length;

bool _hasPositiveDuration(Duration duration) =>
    !duration.isNegative && duration > Duration.zero;

/// Local messages and per-segment fallbacks for one background preparation.
class BackgroundSnapshotProgress {
  BackgroundSnapshotProgress({
    this.previous = const [],
    this.onImageRequest,
    this.diagnostics,
  });

  final List<Message> previous;
  final Future<void> Function(
    String messageId,
    String? providerId,
    bool rolePreset,
  )?
  onImageRequest;
  final Map<String, Object?> Function()? diagnostics;

  static final _zoneKey = Object();
  static BackgroundSnapshotProgress? get _current =>
      Zone.current[_zoneKey] as BackgroundSnapshotProgress?;

  List<Message> _messages = const [];

  /// A stable copy, including media already resolved by this attempt.
  List<Message> get messages => List.unmodifiable(_messages);

  Future<T> run<T>(Future<T> Function() body) {
    _messages = const [];
    return runZoned(body, zoneValues: {_zoneKey: this});
  }
}

/// TTS 处理服务
///
/// 提供统一的消息交付入口，自动处理 TTS 语音段的顺序生成和发送。
class ChatTtsHandler {
  final Ref _ref;
  final TtsPlayerManager? _ttsManager;
  final ChatMultimodalDeliveryPlanner _deliveryPlanner =
      const ChatMultimodalDeliveryPlanner();
  Future<void> _storeMutationQueue = Future<void>.value();
  final Map<Future<void>, String> _backgroundTasks = <Future<void>, String>{};

  /// TTS 失败回退通知回调
  TtsFallbackNotifier? onTtsFallback;

  ChatTtsHandler(this._ref) : _ttsManager = _ref.read(ttsPlayerManagerProvider);

  // 会话任务计数由实际合成／生图执行器配对维护，交付层不恢复全局旧状态。
  late final ChatPendingTtsResolver _pendingTtsResolver =
      ChatPendingTtsResolver(
        ref: _ref,
        ttsManager: _ttsManager,
        enqueueStoreMutation: _enqueueStoreMutation,
        onTtsFallback: (reason) => onTtsFallback?.call(reason),
      );

  late final ChatDeferredImageDelivery _deferredImageDelivery =
      ChatDeferredImageDelivery(
        ref: _ref,
        enqueueStoreMutation: _enqueueStoreMutation,
        runBackgroundTask: _runBackgroundTask,
      );

  Future<void> _enqueueStoreMutation(Future<void> Function() action) {
    final future = _storeMutationQueue.catchError((_) {}).then((_) => action());
    _storeMutationQueue = future.catchError((_) {});
    return future;
  }

  Future<Duration> _loadSequentialSegmentDelay() async {
    final settings = await _ref.read(appSettingsProvider.future);
    final milliseconds = (settings.streamSegmentDelaySeconds * 1000).round();
    if (milliseconds <= 0) {
      return Duration.zero;
    }
    return Duration(milliseconds: milliseconds);
  }

  Future<void> _waitSequentialSegmentDelay(Duration delay) async {
    if (!_hasPositiveDuration(delay)) {
      return;
    }
    await Future<void>.delayed(delay);
  }

  void _runBackgroundTask(String label, Future<void> Function() task) {
    late final Future<void> future;
    future = (() async {
      AndroidGenerationKeepAliveLease? keepAliveLease;
      try {
        try {
          keepAliveLease =
              await AndroidKeepAliveManager.acquireGenerationLease();
        } catch (e) {
          AppLogger.warning(
            'ChatTtsHandler',
            '后台多模态任务启动临时守护失败，将继续执行',
            metadata: {'label': label, 'error': e.toString()},
          );
        }
        await task();
      } catch (e) {
        AppLogger.error(
          'ChatTtsHandler',
          '后台多模态任务失败',
          metadata: {'label': label, 'error': e.toString()},
        );
      } finally {
        try {
          await keepAliveLease?.release();
        } catch (e) {
          AppLogger.warning(
            'ChatTtsHandler',
            '后台多模态任务释放临时守护失败',
            metadata: {'label': label, 'error': e.toString()},
          );
        }
        _backgroundTasks.remove(future);
      }
    }());
    _backgroundTasks[future] = label;
    unawaited(future);
  }

  @visibleForTesting
  Future<void> debugWaitForBackgroundTasks({String? labelPrefix}) async {
    while (true) {
      final pending = <Future<void>>[
        for (final entry in _backgroundTasks.entries)
          if (labelPrefix == null || entry.value.startsWith(labelPrefix))
            entry.key,
      ];
      if (pending.isEmpty) {
        return;
      }
      await Future.wait(pending);
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// Resolves multimodal segments without publishing partial messages. Normal
  /// chat keeps its streaming delivery; background enrichment commits this list
  /// and its raw payload together only after preparation succeeds.
  Future<List<Message>> prepareBackgroundSnapshot({
    required String convId,
    required Message rawMessage,
    required AssistantMessageBuildResult buildResult,
    required String replyText,
    required List<PluginEvent> pluginEvents,
    required bool ttsEnabled,
    bool fallbackFailedMedia = false,
  }) async {
    final request = VoiceRequest.forEvents(pluginEvents);
    if (request != null && !identical(request, VoiceRequest.current)) {
      return request.run(
        () => prepareBackgroundSnapshot(
          convId: convId,
          rawMessage: rawMessage,
          buildResult: buildResult,
          replyText: replyText,
          pluginEvents: pluginEvents,
          ttsEnabled: ttsEnabled,
          fallbackFailedMedia: fallbackFailedMedia,
        ),
      );
    }
    final deliveryReplyText =
        ChatMessageProjectionCodec.displayReplyText(rawMessage.rawPayload) ??
        replyText;
    final progress = BackgroundSnapshotProgress._current;
    final hasTtsEvents = pluginEvents.any((e) => e.type == 'tts_convert');
    // Unclaimed tags (disabled plugin, missing channel, or over the request
    // limit) still own a display slot, but never authorize a network call.
    final imageEvents = pluginEvents
        .where((e) => e.type == 'image_generate')
        .iterator;
    var hasEvent = imageEvents.moveNext();
    final imageSlots = <PluginEvent>[];
    final unavailable = <int>{};
    for (final tag in firstPartyContentTagScanner.scan(deliveryReplyText)) {
      if (tag is! ContentTagElement ||
          !tag.closed ||
          !ImagePlugin.isInlineImageElement(tag) ||
          tag.inner.trim().isEmpty) {
        continue;
      }
      if (hasEvent &&
          (imageEvents.current.data['tag'] == null ||
              imageEvents.current.data['tag'] == tag.raw)) {
        imageSlots.add(imageEvents.current);
        hasEvent = imageEvents.moveNext();
      } else {
        unavailable.add(imageSlots.length);
        imageSlots.add(
          PluginEvent(
            pluginId: 'image',
            type: 'image_generate',
            data: {'tag': tag.raw},
          ),
        );
      }
    }
    final previous = progress?.previous ?? const <Message>[];
    final oldAudio = previous.where((m) => m.audios.isNotEmpty).toList();
    if (!hasTtsEvents && imageSlots.isEmpty && oldAudio.isEmpty) {
      progress?._messages = List.of(buildResult.messages);
      return buildResult.messages;
    }
    final steps = _deliveryPlanner.planSequentialSteps(
      replyText: deliveryReplyText,
      pluginEvents: [
        ...pluginEvents.where((e) => e.type != 'image_generate'),
        ...imageSlots,
      ],
      canGenerateTts: (hasTtsEvents && ttsEnabled) || oldAudio.isNotEmpty,
      allowTtsTextFallback: true,
      skipTextSegments: false,
      pendingTtsPlaceholderBuilder: (text) =>
          _buildPendingTtsPlaceholderMessage(
            text,
            sourceMessageId: rawMessage.id,
          ),
      stickerMessageBuilder: (segment) => _buildStickerMessageFromSegment(
        segment,
        sourceMessageId: rawMessage.id,
      ),
    );
    String segmentId(int index) => '${rawMessage.id}_segment_$index';
    Message textMessage(String id, String content) => Message(
      id: id,
      role: 'assistant',
      content: content,
      createdAt: rawMessage.createdAt,
      sourceMessageId: rawMessage.id,
    );

    final drawing = _drawingSnapshot(pluginEvents);
    final messages = <Message>[];
    final skip = <int>{};
    final retryIds = <int, String>{};
    final oldImages = previous
        .where(
          (m) => m.images.isNotEmpty && !RegExp(r'__image_\d+$').hasMatch(m.id),
        )
        .toList();
    final imageCount = steps
        .where(
          (step) => step.type == ChatSequentialMultimodalStepType.deferredImage,
        )
        .length;
    Object? firstFailure;
    var imageIndex = 0;
    // Seed every slot before the first await. A timeout must preserve even
    // successes that come after the stalled request in the original reply.
    for (final (index, step) in steps.indexed) {
      final id = segmentId(index);
      switch (step.type) {
        case ChatSequentialMultimodalStepType.text:
          messages.add(textMessage(id, step.text!));
        case ChatSequentialMultimodalStepType.sticker:
          messages.add(
            step.message!.copyWith(
              sourceMessageId: rawMessage.id,
              createdAt: rawMessage.createdAt,
            ),
          );
        case ChatSequentialMultimodalStepType.pendingTts:
          final text = step.message!.audios.single.text ?? '';
          // Older snapshots used canonical supplement IDs, not segment IDs.
          final audio = oldAudio
              .where(
                (m) =>
                    (m.id == id ||
                        (!m.id.startsWith('${rawMessage.id}_segment_') &&
                            m.audios.single.text?.trim() == text.trim())) &&
                    m.audios.single.url.trim().isNotEmpty &&
                    m.audios.single.status == BlockStatus.success,
              )
              .firstOrNull;
          messages.add(audio ?? textMessage(id, text));
          if (audio != null) oldAudio.remove(audio);
          if (audio != null || !ttsEnabled || !hasTtsEvents) skip.add(index);
        case ChatSequentialMultimodalStepType.deferredImage:
          // A timeout before plugin parsing can merge surrounding text. The
          // drawing order is stable even if subsequent text slot IDs change.
          final old = oldImages.length == imageCount
              ? oldImages[imageIndex]
              : oldImages.where((m) => m.id == id).firstOrNull;
          final images = [
            if (old != null) ...[
              ...old.images,
              for (final m in previous)
                if (m.id.startsWith('${old.id}__image_')) ...m.images,
            ],
          ];
          if (old != null) retryIds[index] = old.id;
          if (images.isNotEmpty &&
              images.every(
                (block) =>
                    block.status == BlockStatus.success &&
                    ((block.localPath?.trim().isNotEmpty ?? false) ||
                        (block.url?.trim().isNotEmpty ?? false)),
              )) {
            messages.add(old!.copyWith(id: id, blocks: images));
            skip.add(index);
          } else {
            messages.add(
              old?.images.firstOrNull?.status == BlockStatus.error
                  ? old!.copyWith(id: id)
                  : _deferredImageDelivery.buildPendingPlaceholderMessage(
                      messageId: id,
                      prompt: step.imagePrompt!,
                      createdAt: rawMessage.createdAt,
                      sourceMessageId: rawMessage.id,
                      drawingSnapshot: drawing,
                      status: BlockStatus.error,
                    ),
            );
            if (unavailable.contains(imageIndex)) {
              skip.add(index);
              // No plugin event means no authorized image request to retry.
              AppLogger.warning(
                'ChatDeferredImageDelivery',
                'Inline image not scheduled',
                metadata: {
                  ...?progress?.diagnostics?.call(),
                  'messageId': rawMessage.id,
                  'phase': 'plugin',
                  'errorType': 'no_image_event',
                },
              );
            }
          }
          imageIndex++;
      }
    }
    progress?._messages = messages;

    void retainSnapshot(int index, ImageGenerationSnapshot? snapshot) {
      if (snapshot == null) return;
      final message = messages[index];
      final image = message.images.single;
      messages[index] = message.copyWith(
        blocks: [
          ImageBlock(
            id: image.id,
            messageId: message.id,
            createdAt: image.createdAt,
            prompt: snapshot.prompt,
            generationSnapshot: snapshot,
            width: snapshot.width,
            height: snapshot.height,
            status: BlockStatus.error,
          ),
        ],
      );
    }

    for (final (index, step) in steps.indexed) {
      if (skip.contains(index)) continue;
      final cancellation = RequestControl.cancellation;
      cancellation?.throwIfCancelled();
      try {
        final Message resolved;
        switch (step.type) {
          case ChatSequentialMultimodalStepType.text:
          case ChatSequentialMultimodalStepType.sticker:
            continue;
          case ChatSequentialMultimodalStepType.pendingTts:
            if (_ttsManager == null) {
              throw StateError('Background TTS manager unavailable');
            }
            final pending = step.message!;
            final id = segmentId(index);
            Message? audioMessage;
            await _pendingTtsResolver.resolveSinglePendingMessage(
              convId: convId,
              message: pending,
              persistResult: false,
              onAudioResolved: (url, duration) {
                if (url.trim().isEmpty) return;
                audioMessage = Message.fromBlocks(
                  id: id,
                  role: 'assistant',
                  sourceMessageId: rawMessage.id,
                  createdAt: rawMessage.createdAt,
                  blocks: [
                    AudioBlock(
                      messageId: id,
                      url: url,
                      text: pending.audios.single.text,
                      durationSeconds: duration,
                    ),
                  ],
                );
              },
            );
            resolved =
                audioMessage ??
                (throw StateError('Background TTS audio unavailable'));
          case ChatSequentialMultimodalStepType.deferredImage:
            resolved = await _deferredImageDelivery.prepareSnapshotImage(
              convId: convId,
              prompt: step.imagePrompt!,
              messageId: segmentId(index),
              drawingSnapshot: drawing,
              diagnostics: progress?.diagnostics,
              beforeRequest: (snapshot, rolePreset) async {
                retainSnapshot(index, snapshot);
                await progress?.onImageRequest?.call(
                  retryIds[index] ?? segmentId(index),
                  snapshot?.providerId,
                  rolePreset,
                );
              },
            );
        }
        cancellation?.throwIfCancelled();
        messages[index] = resolved.copyWith(
          sourceMessageId: rawMessage.id,
          createdAt: rawMessage.createdAt,
        );
      } catch (error) {
        cancellation?.throwIfCancelled();
        if (error is SnapshotImageFailure) {
          retainSnapshot(index, error.generationSnapshot);
        }
        firstFailure ??= error;
      }
    }
    if (!fallbackFailedMedia && firstFailure != null) throw firstFailure;
    return messages;
  }

  /// 统一的消息交付入口
  ///
  /// 根据是否包含 TTS 标签，自动选择交付策略：
  /// - 无 TTS：直接交付所有消息
  /// - 有 TTS：按 <tts> 标签分段，文本直接发，语音生成完再发
  ///
  /// [convId] 会话 ID
  /// [userMsgId] 用户消息 ID（用于标记发送成功）
  /// [buildResult] 消息构建结果（只含文本消息，TTS 段在此方法内处理）
  /// [replyText] 无 raw 展示载荷时的回复文本；有载荷时优先使用 displayReplyText
  /// [pluginEvents] 插件事件列表
  /// [ttsEnabled] 是否启用 TTS
  Future<void> deliverSegmentedMessages({
    required String convId,
    required String userMsgId,
    required AssistantMessageBuildResult buildResult,
    required String replyText,
    required List<PluginEvent> pluginEvents,
    required bool ttsEnabled,
    bool appendAfterStreamText = false,
    List<String>? streamTextMessageIds,
    List<Message>? streamPendingTtsMessages,
    bool streamTtsResolutionManaged = false,
    TraceLogger? trace,
    FutureOr<bool> Function()? shouldCommit,
  }) async {
    // 后补段下游只拿原文存活守卫，调用方的代次只在入口查这一次。
    if (shouldCommit != null && !await shouldCommit()) return;
    final request = VoiceRequest.forEvents(pluginEvents);
    if (request != null && !identical(request, VoiceRequest.current)) {
      return request.run(
        () => deliverSegmentedMessages(
          convId: convId,
          userMsgId: userMsgId,
          buildResult: buildResult,
          replyText: replyText,
          pluginEvents: pluginEvents,
          ttsEnabled: ttsEnabled,
          appendAfterStreamText: appendAfterStreamText,
          streamTextMessageIds: streamTextMessageIds,
          streamPendingTtsMessages: streamPendingTtsMessages,
          streamTtsResolutionManaged: streamTtsResolutionManaged,
          trace: trace,
          shouldCommit: shouldCommit,
        ),
      );
    }
    final deliveryReplyText =
        ChatMessageProjectionCodec.displayReplyText(
          buildResult.rawMessage?.rawPayload,
        ) ??
        replyText;
    final hasTtsEvents = pluginEvents.any((e) => e.type == 'tts_convert');
    final hasImageEvents = pluginEvents.any((e) => e.type == 'image_generate');
    final sourceMessageId = buildResult.rawMessage?.id;
    final diagnostics = _ref.read(frontendDiagnosticsProvider);
    final diagnosticContext = diagnostics.forTurn(userMsgId);
    if (sourceMessageId != null) {
      diagnostics.bindMessage(sourceMessageId, diagnosticContext);
    }
    for (final message in buildResult.messages) {
      diagnostics.bindMessage(message.id, diagnosticContext);
    }

    // 检查是否有工具音频（路径 A：speak 工具产生的音频）
    final hasToolAudio = buildResult.messages.any(
      (m) => m.blocks?.any((b) => b is AudioBlock) ?? false,
    );
    final canGenerateTts =
        hasTtsEvents && ttsEnabled && _ttsManager != null && !hasToolAudio;

    FutureOr<bool> Function()? supplementGuard;
    if (shouldCommit != null) {
      supplementGuard = () => sourceMessageId == null
          ? Future.value(false)
          : _ref
                .read(chatHistoryStoreProvider)
                .isRawMessageActive(
                  conversationId: convId,
                  messageId: sourceMessageId,
                );
    }
    if (appendAfterStreamText) {
      await _deliverPostStreamSupplements(
        convId: convId,
        userMsgId: userMsgId,
        buildResult: buildResult,
        replyText: deliveryReplyText,
        pluginEvents: pluginEvents,
        canGenerateTts: canGenerateTts,
        hasImageEvents: hasImageEvents,
        streamTextMessageIds: streamTextMessageIds,
        streamPendingTtsMessages: streamPendingTtsMessages,
        streamTtsResolutionManaged: streamTtsResolutionManaged,
        shouldCommit: supplementGuard,
        sourceMessageId: sourceMessageId,
        trace: trace,
      );
      return;
    }

    // 没有需要后补的多模态内容 → 直接交付
    if (!canGenerateTts && !hasImageEvents) {
      await _ref
          .read(chatSendServiceProvider)
          .deliverAssistantMessages(
            convId: convId,
            userMsgId: userMsgId,
            buildResult: buildResult,
            trace: trace,
            shouldCommit: shouldCommit,
          );
      return;
    }

    if (buildResult.rawMessage != null) {
      await _ref
          .read(chatHistoryStoreProvider)
          .appendAssistantRawMessage(
            conversationId: convId,
            userMessageId: userMsgId,
            rawMessage: buildResult.rawMessage!,
            projectedMessages: const <Message>[],
            lastMessagePreview: buildResult.lastMessageText,
            updateShortWindow: false,
            shouldCommit: shouldCommit,
          );
    }

    // 有后补多模态标签 → 按段顺序发送（同时处理图片 / TTS / 表情包）
    await _deliverWithMultimodalSegments(
      convId: convId,
      userMsgId: userMsgId,
      replyText: deliveryReplyText,
      pluginEvents: pluginEvents,
      canGenerateTts: canGenerateTts,
      sourceMessageId: sourceMessageId,
      shouldCommit: supplementGuard,
      trace: trace,
    );
  }

  /// 按多模态标签分段，顺序发送文本、语音和表情包消息
  ///
  /// 流程：
  /// 1. 解析 replyText 得到 [text, tts, text, sticker, text, ...] 片段
  /// 2. 遍历片段：
  ///    - text 段 → 直接添加为文本消息
  ///    - tts 段 → 调用 TtsPlayerManager 生成语音 → 成功则发语音消息，失败则发文本消息
  ///    - sticker 段 → 直接添加为表情包消息
  /// 3. 每发完一段就更新对话，用户实时看到消息
  Future<void> _deliverPostStreamSupplements({
    required String convId,
    required String userMsgId,
    required AssistantMessageBuildResult buildResult,
    required String replyText,
    required List<PluginEvent> pluginEvents,
    required bool canGenerateTts,
    required bool hasImageEvents,
    required List<String>? streamTextMessageIds,
    required List<Message>? streamPendingTtsMessages,
    required bool streamTtsResolutionManaged,
    required String? sourceMessageId,
    TraceLogger? trace,
    FutureOr<bool> Function()? shouldCommit,
  }) async {
    final pendingStreamTts =
        streamPendingTtsMessages
            ?.where(ChatPendingTtsResolver.isPendingPlaceholder)
            .toList(growable: false) ??
        const <Message>[];
    final hasStreamTts = streamPendingTtsMessages?.isNotEmpty ?? false;

    final ids =
        streamTextMessageIds
            ?.where((id) => id.trim().isNotEmpty)
            .toList(growable: false) ??
        const <String>[];
    if (ids.isEmpty) {
      final supplements = _extractNonTextMessages(
        buildResult.messages,
        includeEmoji: hasStreamTts ? true : !canGenerateTts,
      );
      await _deliverSupplementMessages(
        shouldCommit: shouldCommit,
        convId: convId,
        messages: supplements,
        trace: trace,
      );
      if (pendingStreamTts.isNotEmpty && !streamTtsResolutionManaged) {
        _schedulePendingStreamTtsResolution(
          shouldCommit: shouldCommit,
          convId: convId,
          messages: pendingStreamTts,
          trace: trace,
        );
      }
      final shouldGenerateDeferredTts = canGenerateTts && !hasStreamTts;
      if (shouldGenerateDeferredTts || hasImageEvents) {
        _runBackgroundTask('post_stream_no_anchor_supplements', () {
          return _deliverWithMultimodalSegments(
            shouldCommit: shouldCommit,
            convId: convId,
            userMsgId: userMsgId,
            replyText: replyText,

            pluginEvents: pluginEvents,
            canGenerateTts: shouldGenerateDeferredTts,
            skipTextSegments: true,
            markUserMessageAsSent: false,
            allowTtsTextFallback: true,
            sourceMessageId: sourceMessageId,
            trace: trace,
          );
        });
      }
      return;
    }

    final insertOps = <ChatSupplementInsertOp>[
      ..._collectBuildResultSupplementOps(
        buildResult.messages,
        includeEmoji: !canGenerateTts,
        startOrder: 0,
      ),
    ];

    if (insertOps.isNotEmpty) {
      _sortInsertOps(insertOps);
      await _insertSupplementsAroundStreamTextSequentially(
        shouldCommit: shouldCommit,
        convId: convId,
        streamTextMessageIds: ids,
        insertOps: insertOps,
        trace: trace,
      );
    }

    if (canGenerateTts || hasImageEvents) {
      await _scheduleDeferredStreamSupplements(
        shouldCommit: shouldCommit,
        convId: convId,
        replyText: replyText,

        pluginEvents: pluginEvents,
        canGenerateTts: canGenerateTts,
        streamTextMessageIds: ids,
        startOrder: insertOps.length,
        includeTts: !hasStreamTts,
        sourceMessageId: sourceMessageId,
        trace: trace,
      );
    }

    if (pendingStreamTts.isNotEmpty && !streamTtsResolutionManaged) {
      _schedulePendingStreamTtsResolution(
        shouldCommit: shouldCommit,
        convId: convId,
        messages: pendingStreamTts,
        trace: trace,
      );
    }
  }

  List<Message> _extractNonTextMessages(
    List<Message> messages, {
    bool includeEmoji = true,
  }) {
    final result = <Message>[];
    for (final message in messages) {
      final normalized = _toNonTextMessage(message, includeEmoji: includeEmoji);
      if (normalized != null) {
        result.add(normalized);
      }
    }
    return result;
  }

  Message? _toNonTextMessage(Message message, {required bool includeEmoji}) {
    final blocks = message.blocks;
    if (blocks == null || blocks.isEmpty) {
      return null;
    }

    final nonTextBlocks = <MessageBlock>[];
    for (final block in blocks) {
      if (block is TextBlock) continue;
      if (!includeEmoji && block is EmojiBlock) continue;
      nonTextBlocks.add(block);
    }

    if (nonTextBlocks.isEmpty) {
      return null;
    }
    return message.copyWith(content: '', blocks: nonTextBlocks);
  }

  Future<void> _deliverSupplementMessages({
    required String convId,
    required List<Message> messages,
    TraceLogger? trace,
    FutureOr<bool> Function()? shouldCommit,
  }) async {
    if (messages.isEmpty) return;
    final segmentDelay = await _loadSequentialSegmentDelay();
    for (final message in messages) {
      await _waitSequentialSegmentDelay(segmentDelay);
      await _ref
          .read(chatHistoryStoreProvider)
          .appendMessage(
            shouldCommit: shouldCommit,
            conversationId: convId,
            message: message,
            lastMessagePreview: message.displayText,
          );
    }
    trace?.note(
      '后补消息已直接写入前端时间线',
      metadata: {'convId': convId, 'count': messages.length},
    );
  }

  Future<void> _scheduleDeferredStreamSupplements({
    required String convId,
    required String replyText,
    required List<PluginEvent> pluginEvents,
    required bool canGenerateTts,
    required List<String> streamTextMessageIds,
    required int startOrder,
    required bool includeTts,
    required String? sourceMessageId,
    TraceLogger? trace,
    FutureOr<bool> Function()? shouldCommit,
  }) async {
    final plan = _deliveryPlanner.planPostStreamSupplements(
      replyText: replyText,
      pluginEvents: pluginEvents,
      canGenerateTts: canGenerateTts,
      includeTts: includeTts,
      startOrder: startOrder,
      pendingImagePlaceholderBuilder: (prompt) =>
          _deferredImageDelivery.buildPendingPlaceholderMessage(
            messageId: genId('img'),
            prompt: prompt,
            createdAt: DateTime.now(),
            sourceMessageId: sourceMessageId,
            drawingSnapshot: _drawingSnapshot(pluginEvents),
          ),
      pendingTtsPlaceholderBuilder: (ttsText) =>
          _buildPendingTtsPlaceholderMessage(
            ttsText,
            sourceMessageId: sourceMessageId,
          ),
      stickerMessageBuilder: (segment) => _buildStickerMessageFromSegment(
        segment,
        sourceMessageId: sourceMessageId,
      ),
    );

    if (plan.insertOps.isNotEmpty) {
      _sortInsertOps(plan.insertOps);
      await _insertSupplementsAroundStreamTextSequentially(
        shouldCommit: shouldCommit,
        convId: convId,
        streamTextMessageIds: streamTextMessageIds,
        insertOps: plan.insertOps,
        trace: trace,
      );
    }

    for (final pendingMessage in plan.pendingTtsMessages) {
      _scheduleSinglePendingTtsResolution(
        shouldCommit: shouldCommit,
        convId: convId,
        message: pendingMessage,
      );
    }

    if (plan.imagePrompts.isEmpty) {
      return;
    }
    final deferredImageJobs = <DeferredImageJob>[
      for (var i = 0; i < plan.pendingImageMessages.length; i++)
        DeferredImageJob(
          messageId: plan.pendingImageMessages[i].id,
          prompt: plan.imagePrompts[i],
          createdAt: plan.pendingImageMessages[i].createdAt,
          sourceMessageId: sourceMessageId,
          hasPlaceholder: true,
          failureAnchorMessageId: streamTextMessageIds.isNotEmpty
              ? streamTextMessageIds.last
              : null,
        ),
    ];
    _deferredImageDelivery.scheduleJobs(
      convId: convId,
      jobs: deferredImageJobs,
      drawingSnapshot: _drawingSnapshot(pluginEvents),
      shouldCommit: shouldCommit,
    );
  }

  Map<String, dynamic>? _drawingSnapshot(List<PluginEvent> events) {
    final raw = events
        .where((e) => e.type == 'image_generate')
        .map((e) => e.data['drawingConfig'])
        .whereType<Map>()
        .firstOrNull;
    return raw == null ? null : Map<String, dynamic>.from(raw);
  }

  Future<void> resolvePendingStreamMessage({
    required String convId,
    required Message message,
    void Function(String audioUrl, double? durationSeconds)? onAudioResolved,
    void Function(String text)? onTextFallback,
    bool persistResult = true,
    bool Function()? shouldApplyResult,
  }) {
    return _pendingTtsResolver.resolveSinglePendingMessage(
      convId: convId,
      message: message,
      onAudioResolved: onAudioResolved,
      onTextFallback: onTextFallback,
      persistResult: persistResult,
      shouldApplyResult: shouldApplyResult,
    );
  }

  void _schedulePendingStreamTtsResolution({
    required String convId,
    required List<Message> messages,
    TraceLogger? trace,
    FutureOr<bool> Function()? shouldCommit,
  }) {
    _runBackgroundTask('pending_stream_tts', () async {
      await _pendingTtsResolver.resolvePendingMessages(
        convId: convId,
        messages: messages,
        trace: trace,
        shouldCommit: shouldCommit,
      );
    });
  }

  void _sortInsertOps(List<ChatSupplementInsertOp> insertOps) {
    _deliveryPlanner.sortInsertOps(insertOps);
  }

  List<ChatSupplementInsertOp> _collectBuildResultSupplementOps(
    List<Message> messages, {
    required bool includeEmoji,
    required int startOrder,
  }) {
    final ops = <ChatSupplementInsertOp>[];
    final hasTextAfter = List<bool>.filled(messages.length, false);
    var seenTextAfter = false;
    for (var i = messages.length - 1; i >= 0; i--) {
      hasTextAfter[i] = seenTextAfter;
      final text = _extractTextPart(messages[i]);
      if (text.trim().isNotEmpty) {
        seenTextAfter = true;
      }
    }
    var textChars = 0;
    var order = startOrder;
    for (var i = 0; i < messages.length; i++) {
      final message = messages[i];
      final textPart = _extractTextPart(message);
      if (textPart.trim().isNotEmpty) {
        textChars += _normalizedTextLength(textPart);
      }
      final nonText = _toNonTextMessage(message, includeEmoji: includeEmoji);
      if (nonText == null) continue;
      ops.add(
        ChatSupplementInsertOp(
          textCharsBefore: textChars,
          order: order++,
          message: nonText,
          forceAppendToTail: !hasTextAfter[i],
        ),
      );
    }
    return ops;
  }

  Message? _buildStickerMessageFromSegment(
    MultimodalSegment segment, {
    String? sourceMessageId,
  }) {
    final assetPath = segment.stickerData?['assetPath'] as String?;
    if (assetPath == null || assetPath.isEmpty) return null;
    final stickerId = segment.stickerData?['stickerId'] as String?;
    final tag = segment.stickerData?['tag'] as String?;
    final stickerMsgId = genId('sticker');
    return Message.fromBlocks(
      id: stickerMsgId,
      role: 'assistant',
      sourceMessageId: sourceMessageId,
      blocks: [
        EmojiBlock(
          messageId: genId('emoji'),
          emojiId: stickerId ?? tag ?? 'unknown',
          path: StickerLibrary.resolveLocalPath(
            assetPath,
            stickerId: stickerId,
          ),
          matchedTag: tag,
        ),
      ],
      createdAt: DateTime.now(),
      status: 'sent',
    );
  }

  Message _buildPendingTtsPlaceholderMessage(
    String ttsText, {
    String? messageId,
    DateTime? createdAt,
    String? sourceMessageId,
  }) {
    return _pendingTtsResolver.buildPendingPlaceholderMessage(
      ttsText,
      messageId: messageId ?? genId('msg'),
      createdAt: createdAt,
      sourceMessageId: sourceMessageId,
    );
  }

  void _scheduleSinglePendingTtsResolution({
    required String convId,
    required Message message,
    FutureOr<bool> Function()? shouldCommit,
  }) {
    _runBackgroundTask('pending_tts_${message.id}', () async {
      await _pendingTtsResolver.resolveSinglePendingMessage(
        convId: convId,
        message: message,
        shouldCommit: shouldCommit,
      );
    });
  }

  String _extractTextPart(Message message) {
    final blocks = message.blocks;
    if (blocks != null && blocks.isNotEmpty) {
      final text = blocks
          .whereType<TextBlock>()
          .map((block) => block.content)
          .join();
      if (text.trim().isNotEmpty) {
        return text;
      }
    }
    return message.content;
  }

  Future<void> _insertSupplementsAroundStreamText({
    required String convId,
    required List<String> streamTextMessageIds,
    required List<ChatSupplementInsertOp> insertOps,
    TraceLogger? trace,
    FutureOr<bool> Function()? shouldCommit,
  }) async {
    if (insertOps.isEmpty) return;
    await _enqueueStoreMutation(() {
      return _ref
          .read(chatHistoryStoreProvider)
          .insertMessagesAroundAnchor(
            shouldCommit: shouldCommit,
            conversationId: convId,
            anchorIds: streamTextMessageIds,
            insertOps: [
              for (final op in insertOps)
                ConversationSupplementInsertOp(
                  textCharsBefore: op.textCharsBefore,
                  message: op.message,
                  forceAppendToTail: op.forceAppendToTail,
                ),
            ],
          );
    });
    trace?.note(
      '后补多模态已按流式文本位置插入',
      metadata: {'convId': convId, 'insertCount': insertOps.length},
    );
  }

  Future<void> _insertSupplementsAroundStreamTextSequentially({
    required String convId,
    required List<String> streamTextMessageIds,
    required List<ChatSupplementInsertOp> insertOps,
    TraceLogger? trace,
    FutureOr<bool> Function()? shouldCommit,
  }) async {
    if (insertOps.isEmpty) return;
    final segmentDelay = await _loadSequentialSegmentDelay();
    for (final op in insertOps) {
      await _waitSequentialSegmentDelay(segmentDelay);
      await _insertSupplementsAroundStreamText(
        shouldCommit: shouldCommit,
        convId: convId,
        streamTextMessageIds: streamTextMessageIds,
        insertOps: <ChatSupplementInsertOp>[op],
      );
    }
    trace?.note(
      '后补多模态已按分段节奏逐条插入',
      metadata: {'convId': convId, 'insertCount': insertOps.length},
    );
  }

  Future<void> _deliverWithMultimodalSegments({
    required String convId,
    required String userMsgId,
    required String replyText,
    required List<PluginEvent> pluginEvents,
    required bool canGenerateTts,
    required String? sourceMessageId,
    bool skipTextSegments = false,
    bool markUserMessageAsSent = true,
    bool allowTtsTextFallback = true,
    TraceLogger? trace,
    FutureOr<bool> Function()? shouldCommit,
  }) async {
    // 下方 markMessageStatus 不带守卫，先在这里拦住失效写入。
    if (shouldCommit != null && !await shouldCommit()) return;
    final segments = chatMessageProcessor.parseMultimodalSegments(
      replyText,
      pluginEvents,
    );
    final segmentDelay = await _loadSequentialSegmentDelay();

    if (segments.isEmpty) {
      if (skipTextSegments && !allowTtsTextFallback) {
        AppLogger.warning(
          'ChatTtsHandler',
          'TTS tags parsed empty, skip text fallback in post-stream mode',
        );
        return;
      }
      AppLogger.warning('ChatTtsHandler', 'TTS 标签解析结果为空，降级交付原始文本');
      final fallbackMsg = Message(
        id: genId('msg'),
        role: 'assistant',
        sourceMessageId: sourceMessageId,
        content: chatMessageProcessor.stripPluginTags(replyText),
        createdAt: DateTime.now(),
        status: 'sent',
      );
      await _waitSequentialSegmentDelay(segmentDelay);
      await _ref
          .read(chatSendServiceProvider)
          .deliverAssistantMessages(
            convId: convId,
            userMsgId: userMsgId,
            buildResult: AssistantMessageBuildResult(
              rawMessage: fallbackMsg,
              messages: [fallbackMsg],
              lastMessageText: fallbackMsg.displayText,
            ),
            trace: trace,
            shouldCommit: shouldCommit,
          );
      return;
    }

    AppLogger.info(
      'ChatTtsHandler',
      '开始多模态分段交付',
      metadata: {
        'convId': convId,
        'segmentCount': segments.length,
        'imageSegments': segments
            .where((s) => s.type == MultimodalSegmentType.image)
            .length,
        'ttsSegments': segments
            .where((s) => s.type == MultimodalSegmentType.tts)
            .length,
        'textSegments': segments
            .where((s) => s.type == MultimodalSegmentType.text)
            .length,
        'stickerSegments': segments
            .where((s) => s.type == MultimodalSegmentType.sticker)
            .length,
      },
    );

    if (markUserMessageAsSent) {
      await _ref
          .read(chatHistoryStoreProvider)
          .markMessageStatus(
            conversationId: convId,
            messageId: userMsgId,
            status: 'sent',
          );
    }

    final steps = _deliveryPlanner.planSequentialSteps(
      replyText: replyText,
      pluginEvents: pluginEvents,
      canGenerateTts: canGenerateTts,
      allowTtsTextFallback: allowTtsTextFallback,
      skipTextSegments: skipTextSegments,
      pendingTtsPlaceholderBuilder: (ttsText) =>
          _buildPendingTtsPlaceholderMessage(
            ttsText,
            sourceMessageId: sourceMessageId,
          ),
      stickerMessageBuilder: (segment) => _buildStickerMessageFromSegment(
        segment,
        sourceMessageId: sourceMessageId,
      ),
    );

    String? lastTextAnchorMessageId;
    final deferredImageJobs = <DeferredImageJob>[];
    final pendingTtsMessages = <Message>[];
    // Raw messages use millisecond timestamps; delayed media must retain its slot.
    int? lastSegmentTime;
    DateTime nextSegmentTime() {
      final now = DateTime.now().millisecondsSinceEpoch;
      final previous = lastSegmentTime;
      final timestamp = previous != null && now <= previous ? previous + 1 : now;
      lastSegmentTime = timestamp;
      return DateTime.fromMillisecondsSinceEpoch(timestamp);
    }

    for (var i = 0; i < steps.length; i++) {
      final step = steps[i];
      final isLast = i == steps.length - 1;

      switch (step.type) {
        case ChatSequentialMultimodalStepType.text:
          final text = step.text?.trim() ?? '';
          if (text.isEmpty) continue;
          await _waitSequentialSegmentDelay(segmentDelay);
          final textMsg = Message(
            id: genId('msg'),
            role: 'assistant',
            sourceMessageId: sourceMessageId,
            content: text,
            createdAt: nextSegmentTime(),
            status: 'sent',
          );
          await _appendMessageToConversation(
            shouldCommit: shouldCommit,
            convId: convId,
            message: textMsg,
            lastMessagePreview: isLast ? textMsg.displayText : null,
          );
          lastTextAnchorMessageId = textMsg.id;
          AppLogger.info(
            'ChatTtsHandler',
            '已发送文本段',
            metadata: {'segmentIndex': i, 'textLength': text.length},
          );
          break;
        case ChatSequentialMultimodalStepType.sticker:
          final stickerMsg = step.message?.copyWith(createdAt: nextSegmentTime());
          if (stickerMsg == null) continue;
          await _waitSequentialSegmentDelay(segmentDelay);
          await _appendMessageToConversation(
            shouldCommit: shouldCommit,
            convId: convId,
            message: stickerMsg,
            lastMessagePreview: isLast ? stickerMsg.displayText : null,
          );
          AppLogger.info(
            'ChatTtsHandler',
            '已发送表情包段',
            metadata: {'segmentIndex': i},
          );
          break;
        case ChatSequentialMultimodalStepType.pendingTts:
          final pendingMessage = step.message?.copyWith(
            createdAt: nextSegmentTime(),
          );
          if (pendingMessage == null) continue;
          await _waitSequentialSegmentDelay(segmentDelay);
          await _appendMessageToConversation(
            shouldCommit: shouldCommit,
            convId: convId,
            message: pendingMessage,
            lastMessagePreview: isLast ? pendingMessage.displayText : null,
          );
          pendingTtsMessages.add(pendingMessage);
          AppLogger.info(
            'ChatTtsHandler',
            '已发送语音占位段',
            metadata: {
              'segmentIndex': i,
              'textLength': pendingMessage.displayText.length,
            },
          );
          break;
        case ChatSequentialMultimodalStepType.deferredImage:
          final imagePrompt = step.imagePrompt?.trim() ?? '';
          if (imagePrompt.isEmpty) continue;
          await _waitSequentialSegmentDelay(segmentDelay);
          final pending = _deferredImageDelivery.buildPendingPlaceholderMessage(
            messageId: genId('img'),
            prompt: imagePrompt,
            createdAt: nextSegmentTime(),
            sourceMessageId: sourceMessageId,
            drawingSnapshot: _drawingSnapshot(pluginEvents),
          );
          await _appendMessageToConversation(
            shouldCommit: shouldCommit,
            convId: convId,
            message: pending,
          );
          deferredImageJobs.add(
            DeferredImageJob(
              messageId: pending.id,
              hasPlaceholder: true,
              prompt: imagePrompt,
              createdAt: pending.createdAt,
              sourceMessageId: sourceMessageId,
              failureAnchorMessageId: lastTextAnchorMessageId,
            ),
          );
          break;
      }
    }

    if (deferredImageJobs.isNotEmpty) {
      _deferredImageDelivery.scheduleJobs(
        convId: convId,
        jobs: deferredImageJobs,
        drawingSnapshot: _drawingSnapshot(pluginEvents),
        shouldCommit: shouldCommit,
      );
    }

    for (final pendingMessage in pendingTtsMessages) {
      _scheduleSinglePendingTtsResolution(
        shouldCommit: shouldCommit,
        convId: convId,
        message: pendingMessage,
      );
    }

    AppLogger.info(
      'ChatTtsHandler',
      '多模态分段交付完成',
      metadata: {
        'convId': convId,
        'totalSegments': steps.length,
        'deferredImageCount': deferredImageJobs.length,
      },
    );
  }

  /// 追加一条消息到对话
  Future<void> _appendMessageToConversation({
    required String convId,
    required Message message,
    String? lastMessagePreview,
    FutureOr<bool> Function()? shouldCommit,
  }) async {
    await _ref
        .read(chatHistoryStoreProvider)
        .appendMessage(
          shouldCommit: shouldCommit,
          conversationId: convId,
          message: message,
          lastMessagePreview: lastMessagePreview,
        );
  }
}

/// Provider
final chatTtsHandlerProvider = Provider((ref) {
  final handler = ChatTtsHandler(ref);

  // 连接到全局通知服务
  try {
    final notificationService = ref.read(
      ttsFallbackNotificationServiceProvider,
    );
    handler.onTtsFallback = notificationService.notify;
  } catch (_) {
    // 服务未初始化，忽略
  }

  return handler;
});
