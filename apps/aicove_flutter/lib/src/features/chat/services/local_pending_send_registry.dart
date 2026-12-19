import 'dart:convert';
import 'dart:io' show pid;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Device-local registry of in-flight user sends.
///
/// Entries are persisted before inserting a `sending` user row and cleared
/// after the row reaches a terminal status (`sent`/`failed`). They stay strictly
/// local (outside sync allowlists) and contain no message content or secrets.
class LocalPendingSendRegistry {
  static const String _keyPrefix = 'aicove.local_pending_send.';

  static String _currentProcessRunId =
      'proc_${DateTime.now().microsecondsSinceEpoch}_$pid';

  static String get currentProcessRunId => _currentProcessRunId;

  @visibleForTesting
  static void setProcessRunIdForTest(String runId) {
    _currentProcessRunId = runId;
  }

  static String _keyFor(String messageId) => '$_keyPrefix$messageId';

  static Future<void> register({
    required String conversationId,
    required String messageId,
  }) async {
    final trimmedId = messageId.trim();
    final trimmedConv = conversationId.trim();
    if (trimmedId.isEmpty || trimmedConv.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final payload = jsonEncode(<String, Object?>{
      'conversationId': trimmedConv,
      'messageId': trimmedId,
      'ownerRunId': _currentProcessRunId,
    });
    final ok = await prefs.setString(_keyFor(trimmedId), payload);
    if (!ok) {
      throw StateError('Failed to persist local pending send entry');
    }
  }

  static Future<void> clear(String messageId) async {
    final trimmedId = messageId.trim();
    if (trimmedId.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_keyFor(trimmedId));
  }

  static Future<void> clearMany(Iterable<String> messageIds) async {
    final ids = messageIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet();
    if (ids.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    for (final id in ids) {
      await prefs.remove(_keyFor(id));
    }
  }

  static Future<Set<String>> staleMessageIds({String? conversationId}) async {
    final targetConv = conversationId?.trim();
    final prefs = await SharedPreferences.getInstance();
    final stale = <String>{};
    for (final key in prefs.getKeys()) {
      if (!key.startsWith(_keyPrefix)) continue;
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) continue;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map) continue;
        final ownerRunId = decoded['ownerRunId']?.toString() ?? '';
        if (ownerRunId == _currentProcessRunId) continue;
        final convId = decoded['conversationId']?.toString().trim() ?? '';
        if (targetConv != null && targetConv.isNotEmpty && convId != targetConv) {
          continue;
        }
        final msgId = decoded['messageId']?.toString().trim() ?? '';
        if (msgId.isNotEmpty) {
          stale.add(msgId);
        }
      } catch (_) {
        // Ignore malformed entries rather than risking recovery of unknown rows.
      }
    }
    return stale;
  }

  static Future<Set<String>> staleConversationIds() async {
    final prefs = await SharedPreferences.getInstance();
    final conversations = <String>{};
    for (final key in prefs.getKeys()) {
      if (!key.startsWith(_keyPrefix)) continue;
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) continue;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map) continue;
        final ownerRunId = decoded['ownerRunId']?.toString() ?? '';
        if (ownerRunId == _currentProcessRunId) continue;
        final convId = decoded['conversationId']?.toString().trim() ?? '';
        if (convId.isNotEmpty) {
          conversations.add(convId);
        }
      } catch (_) {
        // Ignore malformed entries.
      }
    }
    return conversations;
  }
}
