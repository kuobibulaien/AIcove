import 'dart:async';
import 'dart:convert';

import 'package:aicove_agent_kernel/aicove_agent_kernel.dart';
import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../chat/domain/message.dart' as model;

import '../../../core/api/request_control.dart';
import '../../../core/app_logger.dart';
import '../../../core/database/database.dart' as db;
import '../../../core/database/converters/database_converters.dart';
import '../../../core/media/media_store.dart';
import '../../../core/database/database_provider.dart';
import '../../chat/conversation_providers.dart';
import '../../chat/services/chat_frontend_message_projection_service.dart';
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

final backgroundReprocessDeviceIdProvider = FutureProvider<String>(
  (_) => MediaStore.localDeviceId,
);

final backgroundMessageReprocessorProvider =
    Provider<BackgroundMessageReprocessor>((ref) {
      return BackgroundMessageReprocessor(ref);
    });

/// 后台消息多模态补渲染。
///
/// 后台送达路径先存正文，再用本服务准备完整投影；前台仅补漏。
///
/// 安全约束：
/// - 仅来源设备处理；旧数据只在 Android/iOS 上处理；
/// - 保留原始 ID 和时间；本机最多尝试三次，最后一次失败降为文字；
/// - 快照与 `bg_reprocessed` 同时提交；并发编辑时放弃旧结果。
class BackgroundMessageReprocessor {
  BackgroundMessageReprocessor(this._ref);

  static const String _reprocessedFlagKey = 'bg_reprocessed';
  static const _attemptLimit = 3;
  static const _triggerMessagePrefix = 'bg_trigger_';
  static final _inFlightMessageIds = <String>{};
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

  static bool hasMediaTags(String reply) => firstPartyContentTagScanner
      .scan(_normalizeLegacyEmojiTags(reply))
      .any(
        (segment) =>
            segment is ContentTagElement &&
            segment.closed &&
            const {'tts', 'image', 'sticker'}.contains(segment.spec.name),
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
    final rows =
        await (db.select(db.messages)..where(
              (t) =>
                  t.id.like('bg_%') &
                  t.deletedAt.isNull() &
                  t.replacedBy.isNull(),
            ))
            .get();

    // Repair every warm timeline before media/ownership/processed gates: plain
    // text and already-enriched messages can also arrive while the app sleeps.
    final cache = _ref.read(conversationTimelineCacheProvider);
    for (final conversationId in cache.loadedConversationIds) {
      if (cache.peekWindow(conversationId: conversationId, limit: 1) == null) {
        continue;
      }
      final cached = await cache.loadCachedMessages(conversationId);
      final cachedRawIds = {
        for (final message in cached) message.sourceMessageIdOrSelf,
      };
      final recent = await db
          .customSelect(
            'SELECT id FROM messages WHERE conversation_id = ? '
            'AND deleted_at IS NULL AND replaced_by IS NULL '
            'ORDER BY created_at DESC, rowid DESC LIMIT ?',
            variables: [
              Variable<String>(conversationId),
              const Variable<int>(kConversationTimelineSeedMessageCount),
            ],
            readsFrom: {db.messages},
          )
          .get();
      if (recent.any((row) => !cachedRawIds.contains(row.read<String>('id'))) ||
          rows.any(
            (row) =>
                row.conversationId == conversationId &&
                row.id.startsWith('bg_') &&
                (!cachedRawIds.contains(row.id) ||
                    _hasNewBackgroundProjection(row, cached)),
          )) {
        // A warm window may also contain a foreground stream draft with no
        // persisted raw yet. Reload committed rows without losing that draft.
        final stored =
            await (db.selectOnly(db.messages)
                  ..addColumns([db.messages.id])
                  ..where(db.messages.id.isIn(cachedRawIds)))
                .get();
        final storedRawIds = {
          for (final row in stored) row.read(db.messages.id)!,
        };
        final transient = cached
            .where(
              (message) =>
                  !storedRawIds.contains(message.sourceMessageIdOrSelf),
            )
            .toList(growable: false);
        await cache.reloadConversationFromRawStore(conversationId);
        if (transient.isNotEmpty) {
          await cache.replaceMessagesTransient(
            conversationId: conversationId,
            messages: transient,
          );
        }
      }
    }

    for (final row in rows) {
      await reprocessMessage(row, timeout: backgroundMediaBudget);
    }
  }

  // Another isolate can enrich a text anchor already in this warm window.
  // Comparing raw IDs alone misses that update.
  bool _hasNewBackgroundProjection(db.Message row, List<model.Message> cached) {
    final payload = _decodePayload(row.rawPayload);
    if (payload?[_reprocessedFlagKey] != true) return false;
    final current = cached.where((m) => m.sourceMessageIdOrSelf == row.id);
    final resolved = const ChatFrontendMessageProjectionService()
        .projectMessage(MessageConverter.fromDb(row));
    String shape(model.Message message) =>
        '${message.displayText}:${message.blocks?.map((block) => block.type.name).join(',') ?? ''}';
    return !listEquals(
      current.map(shape).toList(),
      resolved.map(shape).toList(),
    );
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

  Future<bool> reprocessMessage(
    db.Message row, {
    Duration? timeout,
    bool skipClaimGuard = false,
  }) async {
    if (!row.id.startsWith('bg_') ||
        row.deletedAt != null ||
        row.replacedBy != null) {
      return false;
    }
    final payload = _decodePayload(row.rawPayload);
    if (payload == null || payload[_reprocessedFlagKey] == true) return false;
    final rawReply = (ChatMessageProjectionCodec.rawReplyText(payload) ?? '')
        .trim();
    if (!hasMediaTags(rawReply) || !_inFlightMessageIds.add(row.id)) {
      return false;
    }

    final clock = Stopwatch()..start();
    Completer<void>? preparationFinished;
    try {
      final database = _ref.read(databaseProvider);
      if (!skipClaimGuard && row.id.startsWith(_triggerMessagePrefix)) {
        final now = DateTime.now();
        final claim = await AutoReplyClaimStore(
          database,
        ).stateOf(row.id.substring(_triggerMessagePrefix.length), now: now);
        if (claim is AutoReplyClaimDelivered && !claim.isStalled(now)) {
          return false;
        }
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

      // A sweep may have read this row just before another run replaced it.
      final current = await _ref
          .read(messageRepositoryProvider)
          .getById(row.id);
      if (current == null ||
          current.deletedAt != null ||
          current.replacedBy != null ||
          current.rawPayload != row.rawPayload ||
          current.content != row.content ||
          current.createdAt != row.createdAt) {
        return false;
      }
      final conversation = (await _ref.read(
        conversationsProvider.future,
      )).where((c) => c.id == row.conversationId).firstOrNull;
      if (conversation == null) return false;

      final preferences = await SharedPreferences.getInstance();
      await preferences.reload();
      final key = '$_attemptPrefix${row.id}';
      final attempts = preferences.getInt(key) ?? 0;
      final terminalAttempt = attempts >= _attemptLimit - 1;
      late model.Message raw;
      late List<model.Message> projected;
      if (attempts >= _attemptLimit) {
        (raw, projected) = _textFallback(
          row.id,
          row.createdAt,
          rawReply,
          payload,
        );
      } else {
        // Persist before any paid work, including attempts that time out.
        if (!await preferences.setInt(key, attempts + 1)) {
          throw StateError('Background attempt budget could not be saved');
        }
        final cancellation = KernelCancellation();
        final finished = preparationFinished = Completer<void>();
        try {
          final preparation = RequestControl.run(cancellation, () async {
            try {
              final settings = await _ref.read(appSettingsProvider.future);
              await ensurePluginConfigsLoaded(_ref);
              cancellation.throwIfCancelled();
              final chatSendService = _ref.read(chatSendServiceProvider);
              final apiResult = await chatSendService
                  .processAssistantReplyWithPlugins(
                    conv: conversation,
                    rawReplyText: _normalizeLegacyEmojiTags(rawReply),
                  );
              cancellation.throwIfCancelled();
              final buildResult = chatSendService.buildAssistantMessages(
                apiResult: apiResult,
                settings: settings,
              );
              final preparedRaw = buildResult.rawMessage!.copyWith(
                id: row.id,
                createdAt: DateTime.fromMillisecondsSinceEpoch(row.createdAt),
                rawPayload: {
                  ...?buildResult.rawMessage!.rawPayload,
                  'rawReplyText': rawReply,
                },
              );
              final messages = await _ref
                  .read(chatTtsHandlerProvider)
                  .prepareBackgroundSnapshot(
                    convId: row.conversationId,
                    rawMessage: preparedRaw,
                    buildResult: buildResult,
                    replyText: apiResult.rawReplyText,
                    pluginEvents: apiResult.pluginEvents,
                    ttsEnabled: settings.ttsEnabled,
                    fallbackFailedMedia: terminalAttempt,
                  );
              return messages.isEmpty
                  ? _textFallback(row.id, row.createdAt, rawReply, payload)
                  : (preparedRaw, messages);
            } finally {
              finished.complete();
            }
          });
          (raw, projected) = await (timeout == null
              ? preparation
              : preparation.timeout(
                  timeout,
                  onTimeout: () {
                    cancellation.cancel();
                    throw TimeoutException(
                      'Background media preparation',
                      timeout,
                    );
                  },
                ));
        } catch (_) {
          // A caller abandoning the wait never publishes a late snapshot.
          if (cancellation.isCancelled || !terminalAttempt) rethrow;
          (raw, projected) = _textFallback(
            row.id,
            row.createdAt,
            rawReply,
            payload,
          );
        } finally {
          // Individual media steps can fall back before their transport exits.
          // Close this attempt's request scope before returning to a headless caller.
          cancellation.cancel();
        }
      }
      final committed = await _ref
          .read(chatHistoryStoreProvider)
          .completeBackgroundMessageSnapshot(
            original: row,
            processedRaw: raw,
            projectedMessages: projected,
          );
      if (!committed) return false;
      AppLogger.info(
        'BackgroundMessageReprocessor',
        'Background message snapshot completed',
        metadata: {
          'messageId': row.id,
          'conversationId': row.conversationId,
          'category': 'backgroundDelivery',
          'event': 'reprocessed',
          'entityId': row.id,
          'phase': 'snapshot',
          'result': 'success',
          'elapsedMs': clock.elapsedMilliseconds,
        },
      );
      return true;
    } catch (e) {
      AppLogger.warning(
        'BackgroundMessageReprocessor',
        'Failed to reprocess background message',
        metadata: {
          'messageId': row.id,
          'category': 'backgroundDelivery',
          'event': 'reprocessFailed',
          'elapsedMs': clock.elapsedMilliseconds,
          'entityId': row.id,
          'phase': 'snapshot',
          'result': 'failed',
          'errorType': e.runtimeType.toString(),
        },
      );
      return false;
    } finally {
      final pending = preparationFinished;
      if (pending == null || pending.isCompleted) {
        _inFlightMessageIds.remove(row.id);
      } else {
        // Some transports only observe cancellation at their next await.
        unawaited(
          pending.future.then((_) => _inFlightMessageIds.remove(row.id)),
        );
      }
    }
  }

  /// Used only when preparation itself fails or the persisted budget is spent.
  /// Keep the original raw payload; explicit display projections retain tag text.
  (model.Message, List<model.Message>) _textFallback(
    String id,
    int createdAt,
    String reply,
    Map<String, dynamic> payload,
  ) {
    final displayInput = _normalizeLegacyEmojiTags(reply);
    var text = firstPartyContentTagScanner.scan(displayInput).map((segment) {
      if (segment is! ContentTagElement || !segment.closed) return segment.raw;
      if (segment.spec.name == 'sticker') {
        final tag = (segment.attributes['tag'] ?? segment.inner).trim();
        return tag.isEmpty ? '[表情]' : '[表情：$tag]';
      }
      return switch (segment.spec.name) {
        'tts' => segment.inner,
        'image' => '[图片：${segment.inner}]',
        _ => segment.raw,
      };
    }).join();
    if (text.trim().isEmpty) {
      text = ChatMessageProjectionCodec.displayReplyText(payload)?.trim() ?? '';
      if (text.isEmpty) text = '[消息]';
    }
    final raw = model.Message(
      id: id,
      role: 'assistant',
      content: reply,
      createdAt: DateTime.fromMillisecondsSinceEpoch(createdAt),
      rawPayload: payload,
    );
    return (
      raw,
      [
        model.Message(
          id: '${id}_fallback',
          role: 'assistant',
          content: text,
          sourceMessageId: id,
          createdAt: raw.createdAt,
        ),
      ],
    );
  }
}
