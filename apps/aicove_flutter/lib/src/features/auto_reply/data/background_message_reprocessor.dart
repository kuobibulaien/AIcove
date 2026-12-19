import 'dart:async';
import 'dart:convert';

import 'package:aicove_agent_kernel/aicove_agent_kernel.dart';
import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../chat/domain/message.dart' as model;
import '../../../core/models/block_status.dart';
import '../../../core/models/message_block.dart';
import '../../chat/services/chat_deferred_image_delivery.dart';
import '../../chat/services/chat_frontend_message_projection_service.dart';
import '../../plugins/image/image_plugin.dart';

import '../../../core/api/request_control.dart';
import '../../../core/app_logger.dart';
import '../../../core/database/database.dart' as db;
import '../../../core/database/converters/database_converters.dart';
import '../../../core/media/media_store.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/sync/cloud_local_write.dart';
import '../../stickers/sticker_library.dart';
import 'background_delivery.dart';
import '../../chat/services/chat_message_projection_codec.dart';
import '../../chat/services/chat_send_service.dart';
import '../../chat/services/chat_tts_handler.dart';
import '../../settings/app_settings.dart';
import '../../plugins/plugin_content_tags.dart';
import '../../plugins/plugin_providers.dart';
import '../../content_tags/domain/content_tag_scanner.dart';
import '../../chat/services/chat_history_store.dart';
import '../../chat/services/conversation_short_window_store.dart';
import 'auto_reply_claim_store.dart';

const backgroundMediaBudget = Duration(seconds: 120);

// The alarm engine has 180 seconds including startup, generation and teardown.
Duration remainingBackgroundMediaBudget(Duration elapsed) {
  final remaining = const Duration(seconds: 160) - elapsed;
  if (remaining.isNegative) return Duration.zero;
  return remaining < backgroundMediaBudget ? remaining : backgroundMediaBudget;
}

final backgroundMediaTimeLeftProvider = Provider<Duration Function()>(
  (_) =>
      () => backgroundMediaBudget,
);

final backgroundReprocessDeviceIdProvider = FutureProvider<String>(
  (_) => MediaStore.localDeviceId,
);

final backgroundMessageReprocessorProvider =
    Provider<BackgroundMessageReprocessor>((ref) {
      return BackgroundMessageReprocessor(ref);
    });

/// 后台消息多模态补渲染。
///
/// 媒体消息先私有暂存，准备完毕后一次提交。已送达的失败段由来源设备补漏。
///
/// 安全约束：
/// - 仅来源设备处理；旧数据只在 Android/iOS 上处理；
/// - 保留原始 ID 和时间；本机最多尝试三次，最后一次失败保留可重画图片；
/// - 快照与 `bg_reprocessed` 同时提交；并发编辑时放弃旧结果。
class BackgroundMessageReprocessor {
  BackgroundMessageReprocessor(this._ref);

  static const String _reprocessedFlagKey = 'bg_reprocessed';
  static const _attemptLimit = 3;
  // Deliberately outside the synced aicove.* preference namespace.
  static const _attemptPrefix = 'local.bg_reprocess.attempts.';

  static final RegExp _legacyEmojiTagPattern = RegExp(
    r'<(/?)emoji(?=[\s/>])',
    caseSensitive: false,
  );

  static String _normalizeLegacyEmojiTags(String text) => text.replaceAllMapped(
    _legacyEmojiTagPattern,
    (match) => '<${match[1]}sticker',
  );

  static bool hasMediaTags(String reply) =>
      _hasTag(reply, const {'tts', 'image', 'sticker'});

  static bool needsNetwork(String reply) =>
      _hasTag(reply, const {'tts', 'image'});

  static bool _hasTag(String reply, Set<String> names) =>
      firstPartyContentTagScanner
          .scan(_normalizeLegacyEmojiTags(reply))
          .any(
            (segment) =>
                segment is ContentTagElement &&
                segment.closed &&
                names.contains(segment.spec.name),
          );

  final Ref _ref;
  Future<void>? _running;
  bool _again = false;

  Future<void> reprocessRecentBackgroundMessages() {
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    return _running = _loop().whenComplete(() => _running = null);
  }

  Future<void> _loop() async {
    do {
      _again = false;
      await _sweep();
    } while (_again);
  }

  Future<void> _sweep() async {
    try {
      await _reprocessInternal();
    } catch (e) {
      AppLogger.warning(
        'BackgroundMessageReprocessor',
        'Reprocess sweep failed',
        metadata: {
          'category': 'backgroundDelivery',
          'event': 'reprocessSweepFailed',
          'phase': 'sweep',
          'result': 'failed',
          'errorType': e.runtimeType.toString(),
        },
      );
    }
  }

  Future<void> _reprocessInternal() async {
    final db = _ref.read(databaseProvider);
    // Background isolates use another connection, so foreground drift streams
    // need an explicit invalidation before reading their committed rows.
    db.markTablesUpdated({
      db.conversations,
      db.messages,
      db.messageBlocks,
      db.messageProjectionMappings,
    });
    final cache = _ref.read(conversationTimelineCacheProvider);
    for (final id in cache.loadedConversationIds.toList()) {
      await cache.refreshBackgroundMessages(id);
    }
    final rows =
        await (db.select(db.messages)..where(
              (t) =>
                  t.id.like('bg_%') &
                  t.deletedAt.isNull() &
                  t.replacedBy.isNull(),
            ))
            .get();

    // Snapshot the repair candidates before recovery: a failed first delivery
    // must not consume another paid attempt during this same sweep.
    await recoverPendingDeliveries();
    for (final row in rows) {
      await reprocessMessage(row);
    }
  }

  static Map<String, dynamic>? _decodePayload(String? encoded) {
    if (encoded == null || encoded.isEmpty) return null;
    try {
      final decoded = jsonDecode(encoded);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  Future<db.Message?> deliver({
    required String conversationId,
    required String triggerId,
    required model.Message message,
    required String summary,
    required Future<bool> Function() shouldCommit,
    String? notificationTitle,
  }) async {
    final database = _ref.read(databaseProvider);
    if (!hasMediaTags(message.content)) {
      final row = await cloudLocalWrite(
        () => ChatHistoryStore.saveBackgroundMessage(
          database: database,
          conversationId: conversationId,
          message: message,
          summary: summary,
          shouldCommit: shouldCommit,
        ),
      );
      if (row != null) {
        try {
          await _ref
              .read(chatHistoryStoreProvider)
              .publishBackgroundAnchor(row);
        } catch (e) {
          _logFailure(row.id, e);
        }
      }
      return row;
    }

    final draft = BackgroundDeliveryDraft(
      row: db.Message(
        id: message.id,
        conversationId: conversationId,
        role: 'assistant',
        status: 'sent',
        summarized: false,
        createdAt: message.createdAt.millisecondsSinceEpoch,
        content: message.content,
        rawPayload: jsonEncode(message.rawPayload),
      ),
      triggerId: triggerId,
      displayText: summary,
      notificationTitle: notificationTitle,
    );
    if (!await _process(draft.row, draft: draft, stage: true)) return null;
    return _ref.read(messageRepositoryProvider).getById(message.id);
  }

  Future<void> recoverPendingDeliveries({
    Future<void> Function(BackgroundDeliveryDraft)? onDelivered,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    for (final key in prefs.getKeys().where(
      (k) => k.startsWith(BackgroundDeliveryDraft.prefix),
    )) {
      try {
        final encoded = prefs.getString(key);
        if (encoded == null) continue;
        final draft = BackgroundDeliveryDraft.decode(encoded);
        if (draft.key != key || !draft.row.id.startsWith('bg_')) continue;
        if (await _process(draft.row, draft: draft)) {
          await onDelivered?.call(draft);
        }
      } catch (error) {
        _logFailure(key, error);
      }
    }
  }

  Future<bool> reprocessMessage(db.Message row, {Duration? timeout}) async {
    if (!row.id.startsWith('bg_') ||
        row.deletedAt != null ||
        row.replacedBy != null) {
      return false;
    }
    try {
      final payload = _decodePayload(row.rawPayload);
      if (payload == null ||
          payload[_reprocessedFlagKey] == true ||
          !hasMediaTags(
            ChatMessageProjectionCodec.rawReplyText(payload) ?? '',
          )) {
        return false;
      }
      final origin = payload['bg_origin_device_id'];
      if (origin is String && origin.isNotEmpty) {
        if (origin !=
            await _ref.read(backgroundReprocessDeviceIdProvider.future)) {
          return false;
        }
      } else if (defaultTargetPlatform != TargetPlatform.android &&
          defaultTargetPlatform != TargetPlatform.iOS) {
        return false;
      }
      return await _process(row, timeout: timeout);
    } catch (error) {
      _logFailure(row.id, error);
      return false;
    }
  }

  void _logFailure(String id, Object error, {Map<String, Object?>? attempt}) {
    AppLogger.warning(
      'BackgroundMessageReprocessor',
      'Background media failed',
      metadata: {
        'messageId': id,
        'category': 'backgroundDelivery',
        'event': 'reprocessFailed',
        'entityId': id,
        'phase': 'snapshot',
        ...?attempt,
        'result': 'failed',
        'errorType': switch (error) {
          TimeoutException() => 'timeout',
          KernelCancelledException() => 'cancelled',
          SnapshotImageFailure() => error.type,
          _ => error.runtimeType.toString(),
        },
      },
    );
  }

  Future<bool> _process(
    db.Message row, {
    BackgroundDeliveryDraft? draft,
    bool stage = false,
    Duration? timeout,
  }) async {
    final database = _ref.read(databaseProvider);
    final leases = AutoReplyClaimStore(database);
    final leaseKey = AutoReplyClaimStore.mediaKey(row.id);
    final cache = _ref.read(conversationTimelineCacheProvider);
    final token = await leases.tryClaimMedia(row.id);
    if (token == null) return false;
    final clock = Stopwatch()..start();
    final pending = <String>{};
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (draft != null) {
        if (stage) {
          await draft.save(prefs);
        } else if (!prefs.containsKey(draft.key)) {
          return false;
        }
      }
      Future<void> clearDraft() async {
        if (draft == null) return;
        try {
          if (!await prefs.remove(draft.key)) {
            throw StateError('Failed to clear pending background delivery');
          }
        } catch (error) {
          // Recovery checks for a committed row before it can spend again.
          _logFailure(row.id, error);
        }
      }

      final current = await _ref
          .read(messageRepositoryProvider)
          .getById(row.id);
      if (draft == null) {
        if (current != row) return false;
      } else if (current != null || !await draft.isCurrent(database)) {
        await clearDraft();
        return false;
      }
      final stored = await _ref
          .read(conversationRepositoryProvider)
          .getById(row.conversationId);
      if (stored == null || stored.deletedAt != null) {
        await clearDraft();
        return false;
      }
      final payload = _decodePayload(row.rawPayload)!;
      final rawReply =
          (ChatMessageProjectionCodec.rawReplyText(payload) ?? row.content)
              .trim();
      final key = '$_attemptPrefix${row.id}';
      final attempts = prefs.getInt(key) ?? 0;
      final terminal = attempts >= _attemptLimit - 1;
      final remaining = _ref.read(backgroundMediaTimeLeftProvider)();
      final budget = timeout != null && timeout < remaining
          ? timeout
          : remaining;
      if (budget <= Duration.zero && !stage && attempts < _attemptLimit) {
        return false;
      }
      var completed = attempts >= _attemptLimit;
      var raw = MessageConverter.fromDb(row);
      final previous = draft == null
          ? const ChatFrontendMessageProjectionService().projectMessage(raw)
          : const <model.Message>[];
      var projected =
          previous.any((m) => m.images.isNotEmpty) ||
              (previous.any((m) => m.audios.isNotEmpty) &&
                  !_hasTag(rawReply, const {'image'}))
          ? previous
          : _fallbackSegments(raw, rawReply);
      final mediaClock = Stopwatch()..start();
      var phase = 'plugins';
      String? imageProviderId;
      bool? rolePreset;
      Map<String, Object?> diagnostics() => {
        'messageId': row.id,
        'attempt': attempts + 1,
        'remainingMs': (budget - mediaClock.elapsed).inMilliseconds.clamp(
          0,
          backgroundMediaBudget.inMilliseconds,
        ),
        'phase': phase,
        if (rolePreset != null) 'rolePreset': rolePreset,
        if (imageProviderId != null) 'providerId': imageProviderId,
      };
      if (!completed && budget > Duration.zero) {
        if (!await prefs.setInt(key, attempts + 1)) {
          throw StateError('Background attempt budget could not be saved');
        }
        final cancellation = KernelCancellation();
        final progress = BackgroundSnapshotProgress(
          previous: previous,
          diagnostics: diagnostics,
          onImageRequest: (id, providerId, matched) async {
            phase = 'image';
            imageProviderId = providerId;
            rolePreset = matched;
            if (draft != null ||
                !cache.loadedConversationIds.contains(row.conversationId)) {
              return;
            }
            pending.add(id);
            await cache.setBackgroundImagePending(
              row.conversationId,
              id,
              pending: true,
            );
          },
        );
        model.Message? builtRaw;
        try {
          final preparation = RequestControl.run(cancellation, () async {
            final settings = await _ref.read(appSettingsProvider.future);
            await ensurePluginConfigsLoaded(_ref);
            cancellation.throwIfCancelled();
            final conversation = ConversationConverter.fromDb(stored);
            final input = _normalizeLegacyEmojiTags(rawReply);
            if (_hasTag(input, const {'sticker'}) &&
                conversation.allowsPlugin('sticker') &&
                _ref.read(stickerPluginConfigProvider).enabled) {
              await StickerLibrary.ensureLoaded(requireLibrary: !terminal);
              cancellation.throwIfCancelled();
            }
            final service = _ref.read(chatSendServiceProvider);
            final api = await service.processAssistantReplyWithPlugins(
              conv: conversation,
              rawReplyText: input,
            );
            cancellation.throwIfCancelled();
            final build = service.buildAssistantMessages(
              apiResult: api,
              settings: settings,
            );
            final prepared = builtRaw = build.rawMessage!.copyWith(
              id: row.id,
              createdAt: DateTime.fromMillisecondsSinceEpoch(row.createdAt),
              rawPayload: {
                ...?build.rawMessage!.rawPayload,
                'rawReplyText': rawReply,
              },
            );
            final handler = _ref.read(chatTtsHandlerProvider);
            phase = 'media';
            return progress.run(
              () => handler.prepareBackgroundSnapshot(
                convId: row.conversationId,
                rawMessage: prepared,
                buildResult: build,
                replyText: api.rawReplyText,
                pluginEvents: api.pluginEvents,
                ttsEnabled: settings.ttsEnabled,
                fallbackFailedMedia: terminal,
              ),
            );
          });
          final messages = await preparation.timeout(budget);
          if (messages.isNotEmpty) {
            raw = builtRaw!;
            projected = messages;
          }
          completed = true;
        } catch (error) {
          _logFailure(row.id, error, attempt: diagnostics());
          final partial = progress.messages;
          if (partial.isEmpty && draft == null && !terminal) return false;
          if (partial.isNotEmpty) {
            raw = builtRaw!;
            projected = partial;
          }
          completed = terminal;
        } finally {
          cancellation.cancel();
        }
      }

      final committed = await _ref
          .read(chatHistoryStoreProvider)
          .completeBackgroundMessageSnapshot(
            original: row,
            processedRaw: raw,
            projectedMessages: projected,
            reprocessed: completed,
            initialSummary: draft?.displayText,
            shouldCommit: () async =>
                await leases.isCurrent(leaseKey, token) &&
                (draft == null || await draft.isCurrent(database)),
            afterCommit: clearDraft,
          );
      if (!committed) {
        if (draft != null && await leases.isCurrent(leaseKey, token)) {
          await clearDraft();
        }
        return false;
      }
      AppLogger.info(
        'BackgroundMessageReprocessor',
        'Background snapshot committed',
        metadata: {
          'messageId': row.id,
          'conversationId': row.conversationId,
          'category': 'backgroundDelivery',
          'event': 'reprocessed',
          'entityId': row.id,
          'phase': 'snapshot',
          'result': !completed
              ? 'retryable'
              : projected
                    .expand((m) => m.images)
                    .any((b) => b.status == BlockStatus.error)
              ? 'image_failed'
              : 'success',
          'elapsedMs': clock.elapsedMilliseconds,
        },
      );
      return true;
    } finally {
      try {
        for (final id in pending) {
          await cache.setBackgroundImagePending(
            row.conversationId,
            id,
            pending: false,
          );
        }
      } finally {
        await leases.release(leaseKey, token);
      }
    }
  }

  /// No plugin/configuration has to be available for a safe projection.
  List<model.Message> _fallbackSegments(model.Message raw, String reply) {
    final result = <model.Message>[];
    final text = StringBuffer();
    String nextId() => '${raw.id}_segment_${result.length}';
    void flush() {
      final content = text.toString().trim();
      text.clear();
      if (content.isEmpty) return;
      result.add(
        model.Message(
          id: nextId(),
          role: 'assistant',
          content: content,
          sourceMessageId: raw.id,
          createdAt: raw.createdAt,
        ),
      );
    }

    final input = _normalizeLegacyEmojiTags(reply);
    for (final segment in firstPartyContentTagScanner.scan(input)) {
      if (segment is! ContentTagElement || !segment.closed) {
        text.write(segment.raw);
      } else if (ImagePlugin.isInlineImageElement(segment)) {
        flush();
        final id = nextId();
        result.add(
          model.Message.fromBlocks(
            id: id,
            role: 'assistant',
            sourceMessageId: raw.id,
            createdAt: raw.createdAt,
            blocks: [
              ImageBlock(
                id: '${id}__b0_image',
                messageId: id,
                prompt: segment.inner.trim(),
                status: BlockStatus.error,
              ),
            ],
          ),
        );
      } else if (segment.spec.name == 'sticker') {
        final tag = (segment.attributes['tag'] ?? segment.inner).trim();
        text.write(tag.isEmpty ? '[表情]' : '[表情：$tag]');
      } else {
        text.write(segment.spec.name == 'tts' ? segment.inner : segment.raw);
      }
    }
    if (result.isEmpty && text.toString().trim().isEmpty) text.write('[消息]');
    flush();
    return result;
  }
}
