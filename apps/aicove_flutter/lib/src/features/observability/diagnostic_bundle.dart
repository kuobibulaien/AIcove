import 'dart:convert';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

final diagnosticLogName =
    RegExp(r'^(?:(?:app|api|trace)_|trace/index_)(\d{4}-\d{2}-\d{2})\.jsonl$');
final _atom = RegExp(r'^[A-Za-z0-9_.:-]{1,160}$');
bool _isAtom(Object? value) => value is String && _atom.hasMatch(value);
bool _isNumber(Object? value) =>
    value is num && value.isFinite && value.abs() < 1e20;

Map<String, Object?> _numbers(Object? value) => value is Map
    ? {
        for (final entry in value.entries.take(40))
          if (_isAtom(entry.key) &&
              (entry.value is bool || _isNumber(entry.value)))
            entry.key as String: entry.value,
      }
    : {};

/// 与电脑采集器允许列表一致；离开应用沙箱之前即丢弃正文和未知字段。
Map<String, Object?>? sanitizeDiagnosticEntry(Object? entry, String name) {
  if (entry is! Map) return null;
  final rawTime = entry['time'] ?? entry['startedAt'];
  final time = rawTime is String ? DateTime.tryParse(rawTime) : null;
  if (time == null) return null;
  final result = <String, Object?>{'time': time.toUtc().toIso8601String()};
  void atoms(Map source, Map<String, Object?> target, List<String> keys) {
    for (final key in keys) {
      if (_isAtom(source[key])) target[key] = source[key];
    }
  }

  void usageFields(Map source, Map<String, Object?> target) {
    for (final key in const ['inputTokens', 'outputTokens', 'cachedInputTokens',
      'cacheWriteTokens', 'reasoningTokens']) {
      if (_isNumber(source[key])) target[key] = source[key];
    }
    if (source['usageEstimated'] is bool) {
      target['usageEstimated'] = source['usageEstimated'];
    }
  }

  atoms(entry, result, ['level']);
  final meta = entry['metadata'];
  if (meta is Map && meta['category'] == 'frontend') {
    final safe = <String, Object?>{'category': 'frontend'};
    for (final key in [
      'schemaVersion',
      'sequence',
      'monotonicUs',
      'pid',
      'isolateId',
      'elapsedMs',
      'itemCount',
      'droppedCount',
      'timeoutMs',
      'rangeStart',
      'rangeEnd',
    ]) {
      if (_isNumber(meta[key])) safe[key] = meta[key];
    }
    atoms(meta, safe, [
      'appRunId',
      'event',
      'operationId',
      'parentOperationId',
      'conversationId',
      'traceId',
      'turnId',
      'messageId',
      'sourceMessageId',
      'pageInstanceId',
      'pageName',
      'phase',
      'reason',
      'errorType',
    ]);
    for (final key in [
      'stackTruncated',
      'stackNonCodeFramesOmitted',
      'errorMessageOmitted',
    ]) {
      if (meta[key] is bool) safe[key] = meta[key];
    }
    final summary = meta['errorSummary'];
    if (const {
          'No element',
          'Too many elements',
          'Future already completed',
          'Cannot add new events after calling close',
          'timeout',
          'range_error',
          'free_form_message_omitted',
        }.contains(summary) ||
        summary is String &&
            RegExp(r'^platform:[A-Za-z_][A-Za-z0-9_]{0,47}$')
                .hasMatch(summary)) {
      safe['errorSummary'] = summary;
    }
    safe['state'] = _numbers(meta['state']);
    final health = _numbers(meta['writerHealth']);
    if (meta['writerHealth'] is Map) {
      atoms(meta['writerHealth'] as Map, health, ['lastErrorType']);
    }
    safe['writerHealth'] = health;
    final locations = meta['codeLocations'];
    if (locations is List) {
      safe['codeLocations'] = [
        for (final location in locations.take(64))
          if (location is String &&
              location.length <= 512 &&
              RegExp(r'^(?:package:|dart:)[A-Za-z0-9_./:-]+$')
                  .hasMatch(location))
            location,
      ];
    }
    final build = meta['build'];
    if (build is Map) {
      final safeBuild = _numbers(build);
      atoms(build, safeBuild, [
        'buildId',
        'buildType',
        'flutterMode',
        'versionName',
        'deviceModel',
        'identityScope',
        'identityErrorType',
      ]);
      safe['build'] = safeBuild;
    }
    result['metadata'] = safe;
  } else if (meta is Map && meta['category'] == 'modelTransport') {
    final safe = <String, Object?>{'category': 'modelTransport'};
    atoms(meta, safe, [
      'traceId', 'turnId', 'operationId', 'event', 'phase', 'errorType',
      'timeoutKind', 'retryAction',
    ]);
    for (final key in [
      'pid', 'osErrorCode', 'roundIndex', 'timeoutMs', 'elapsedMs', 'status', 'bytes', 'byteIdleMs',
      'heartbeats', 'textChars', 'reasoningChars', 'textIdleMs',
      'attempt', 'maxRetries', 'delayMs', 'remainingBudgetMs',
    ]) {
      if (meta[key] is int) safe[key] = meta[key];
    }
    for (final key in ['streaming', 'toolObserved', 'doneMarker']) {
      if (meta[key] is bool) safe[key] = meta[key];
    }
    result['metadata'] = safe;
  } else if (meta is Map &&
      const {'sync', 'backgroundDelivery'}.contains(meta['category'])) {
    final safe = <String, Object?>{};
    atoms(meta, safe, [
      'category',
      'event',
      'entityId',
      'messageId',
      'conversationId',
      'kind',
      'phase',
      'result',
      'errorType',
    ]);
    for (final key in ['elapsedMs', 'pushed', 'pulled', 'failed']) {
      if (_isNumber(meta[key])) safe[key] = meta[key];
    }
    if (meta['complete'] is bool) safe['complete'] = meta['complete'];
    result['metadata'] = safe;
    atoms(entry, result, ['source']);
  } else if (name.startsWith('trace')) {
    usageFields(entry, result);
    if (entry['meta'] is Map) {
      final safeMeta = <String, Object?>{};
      usageFields(entry['meta'] as Map, safeMeta);
      if (safeMeta.isNotEmpty) result['meta'] = safeMeta;
    }
    atoms(entry, result,
        ['traceId', 'sessionId', 'turnId', 'stage', 'status', 'source']);
    for (final key in ['roundIndex', 'eventSeq', 'durationMs']) {
      if (entry[key] is int) result[key] = entry[key];
    }
  } else if (name.startsWith('api_')) {
    usageFields(entry, result);
    atoms(entry, result, ['sessionId', 'turnId']);
    for (final key in [
      'ok',
      'status',
      'durationMs',
      'roundIndex',
      'eventSeq'
    ]) {
      if (entry[key] is int || entry[key] is bool) result[key] = entry[key];
    }
  } else {
    atoms(entry, result, ['traceId', 'source']);
  }
  return result;
}

/// 同一天内应用日志优先于 trace 索引，再优先于 API 日志。
int _logFileRank(String name) => name.startsWith('app_')
    ? 0
    : name.startsWith('trace/')
    ? 1
    : 2;

/// 在工作 isolate 中执行。有界读取活动文件，缺失/截断如实写入 coverage。
Future<Uint8List> createDiagnosticBundle(
  String logDirectory, {
  DateTime? now,
  int maxFile = 16 * 1024 * 1024,
  int maxInput = 64 * 1024 * 1024,
  int maxOutput = 12 * 1024 * 1024,
  int maxLine = 512 * 1024,
  int maxRecords = 20000,
}) async {
  final collectedAt = now ?? DateTime.now();
  final earliest = collectedAt
      .subtract(const Duration(days: 7))
      .toIso8601String()
      .substring(0, 10);
  final root = Directory(logDirectory);
  final limits = <String>{};
  final files = <String, String>{};
  final candidates = <String>[];
  var inputBytes = 0;
  var outputBytes = 0;
  var malformedLines = 0;
  var recordCount = 0;
  var serial = 0;
  final lanes = List.generate(
    4,
    (_) => ListQueue<(int, String, String, int)>(),
  );
  final laneBytes = List.filled(4, 0);
  final readableNames = <String>[];
  if (await root.exists()) {
    for (final sub in ['', 'trace/']) {
      final dir = Directory('$logDirectory/$sub');
      if (await FileSystemEntity.type(dir.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        continue;
      }
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = '$sub${entity.uri.pathSegments.last}';
        final match = diagnosticLogName.firstMatch(name);
        if (match != null && match[1]!.compareTo(earliest) >= 0) {
          candidates.add(name);
        }
      }
    }
  } else {
    limits.add('log_directory_missing');
  }
  candidates.sort((a, b) {
    final date = diagnosticLogName
        .firstMatch(b)![1]!
        .compareTo(diagnosticLogName.firstMatch(a)![1]!);
    return date != 0 ? date : _logFileRank(a).compareTo(_logFileRank(b));
  });
  // Spend the input budget newest-first, then scan oldest-first so that a full
  // lane evicts the oldest records rather than today's.
  final planned = <(String, int, int)>[];
  var plannedBytes = 0;
  for (final name in candidates) {
    if (plannedBytes >= maxInput) {
      limits.add('bundle_budget_reached');
      break;
    }
    try {
      final file = File('$logDirectory/$name');
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        limits.add('$name:file_unavailable');
        continue;
      }
      final size = await file.length();
      final length = size.clamp(0, (maxInput - plannedBytes).clamp(0, maxFile));
      planned.add((name, size - length, length));
      plannedBytes += length;
    } on FileSystemException {
      limits.add('$name:read_failed');
    }
  }
  for (final (name, offset, length) in planned.reversed) {
    try {
      final file = File('$logDirectory/$name');
      final handle = await file.open();
      late Uint8List bytes;
      final tail = offset > 0;
      try {
        if (tail) {
          await handle.setPosition(offset);
          limits.add('$name:tail_read');
        }
        bytes = await handle.read(length);
      } finally {
        await handle.close();
      }
      inputBytes += bytes.length;
      var start = 0;
      for (var i = 0; i < bytes.length; i++) {
        if (bytes[i] != 10) continue;
        final lineStart = start;
        start = i + 1;
        if (tail && lineStart == 0) continue;
        if (i - lineStart > maxLine) {
          limits.add('$name:oversize_line');
          continue;
        }
        try {
          final entry = sanitizeDiagnosticEntry(
            jsonDecode(utf8.decode(Uint8List.sublistView(bytes, lineStart, i))),
            name,
          );
          if (entry == null) continue;
          final line = '${jsonEncode(entry)}\n';
          // Account for escaping in the outer JSON document as well.
          final size = utf8.encode(jsonEncode(line)).length;
          final meta = entry['metadata'] as Map?;
          final level = entry['level']?.toString().toUpperCase();
          final category = meta?['category'];
          final source = entry['source'];
          final lane =
              const {'ERROR', 'FATAL', 'CRITICAL'}.contains(level) ||
                  meta?['phase'] == 'error' ||
                  (category == 'modelTransport' &&
                      const {'failed', 'timeout', 'stalled'}.contains(meta?['event']))
              ? 0
              : category == 'backgroundDelivery' ||
                    source == 'BackgroundMessageReprocessor'
              ? 1
              : category == 'sync' ||
                    source == 'LanSync' ||
                    source == 'CloudSync'
              ? 2
              : 3;
          if (size > maxOutput || maxRecords < 1) {
            limits.add('record_exceeds_output_budget');
            continue;
          }
          lanes[lane].add((serial++, name, line, size));
          laneBytes[lane] += size;
          while (lanes[lane].length > maxRecords ||
              laneBytes[lane] > maxOutput) {
            laneBytes[lane] -= lanes[lane].removeFirst().$4;
            limits.add('bundle_budget_reached');
          }
        } on FormatException {
          malformedLines++;
        }
      }
      if (start < bytes.length) limits.add('$name:incomplete_or_unread_tail');
      readableNames.add(name);
    } on FileSystemException {
      limits.add('$name:read_failed');
    }
  }
  // Reserve a quarter for each lane before lending unused capacity. Selection
  // happens after bounded input scanning, so later critical events survive a
  // history flood. Each lane is independently bounded in memory as well.
  final selected = <(int, String, String, int)>[];
  final selectedIds = <int>{};
  bool add((int, String, String, int) record) {
    if (selected.length >= maxRecords || outputBytes + record.$4 > maxOutput) {
      return false;
    }
    selected.add(record);
    selectedIds.add(record.$1);
    outputBytes += record.$4;
    return true;
  }

  for (final lane in lanes) {
    var bytes = 0, count = 0;
    for (final record in lane.toList().reversed) {
      if (count >= maxRecords ~/ 4 || bytes + record.$4 > maxOutput ~/ 4) break;
      if (add(record)) {
        bytes += record.$4;
        count++;
      }
    }
  }
  for (final lane in lanes) {
    for (final record in lane.toList().reversed) {
      if (!selectedIds.contains(record.$1) && !add(record)) {
        limits.add('bundle_budget_reached');
      }
    }
  }
  selected.sort((a, b) => a.$1.compareTo(b.$1));
  final buffers = {for (final name in readableNames) name: StringBuffer()};
  for (final record in selected) {
    buffers[record.$2]!.write(record.$3);
  }
  for (final entry in buffers.entries) {
    files[entry.key] = entry.value.toString();
  }
  recordCount = selected.length;
  return Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'format': 'aicove-diagnostic-export',
        'formatVersion': 1,
        'collectedAt': collectedAt.toUtc().toIso8601String(),
        'files': files,
        'coverage': {
          'inputBytes': inputBytes,
          'malformedLines': malformedLines,
          'recordCount': recordCount,
          'selectionPolicy':
              'reserved_error_background_sync_normal_then_shared',
          'limits': limits.toList()..sort(),
          'snapshotAtomic': false,
          'processMayStillBeWriting': true,
          'candidateFiles': candidates,
          'payloadPolicy': 'no_database_no_raw_payload_no_free_text',
          'originPolicy': 'exported_lines_not_original_file_line_numbers',
          'window': 'available_files_last_7_days',
        },
      }),
    ),
  );
}
