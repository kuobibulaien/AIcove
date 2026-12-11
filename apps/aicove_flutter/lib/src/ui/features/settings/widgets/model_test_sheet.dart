/// ModelTestSheet - 模型连通性测试弹窗
///
/// 复用「选择模型」导入弹窗的壳与列表布局（搜索 + 可滚动列表 + 底部状态栏）。
/// 测活按小批量并发执行：点单行重测该模型，「全部测试」并发探测当前列表。
///
/// 更新记录：
/// - 2026-09-15: 创建模型测活弹窗，替换详情页内联不可滚动版本
/// - 2026-10-14: 按模型类型分流测活，绘图／语音真实生成一次，识别模型真实建连一次，嵌入标为暂不支持
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../features/observability/model_request_ledger.dart';
import '../../../../features/settings/app_settings.dart';
import '../../../../features/settings/provider_detail/provider_detail_actions.dart';
import '../../../theme/moe_interaction_theme.dart';
import '../../../../ui/theme/tokens.dart';
import '../../../../ui/shared/widgets/index.dart';

/// Uses the shared picker shell; errors are shown in a merged dialog.
Future<void> showModelTestSheet(
  BuildContext context,
  WidgetRef ref, {
  required ProviderAuth provider,
  required String apiKey,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: false,
    constraints: const BoxConstraints(maxWidth: 640),
    builder: (context) =>
        _ModelTestContent(ref: ref, provider: provider, apiKey: apiKey),
  );
}

/// 测活内容
class _ModelTestContent extends StatefulWidget {
  final WidgetRef ref;
  final ProviderAuth provider;
  final String apiKey;

  const _ModelTestContent({
    required this.ref,
    required this.provider,
    required this.apiKey,
  });

  @override
  State<_ModelTestContent> createState() => _ModelTestContentState();
}

class _ModelTestContentState extends State<_ModelTestContent> {
  /// 同时探测的模型数上限，避免大列表一次性打满供应商限流
  static const int _maxConcurrentTests = 6;

  final _searchCtrl = TextEditingController();
  String _searchQuery = '';

  /// null=空闲；queued=排队中；loading=探测中；success/failure=已出结果
  final _states = <String, _ModelTestState>{};

  /// 失败行的原因原文，重测开始时清掉
  final _errors = <String, String>{};

  /// 本轮并发探测中失败的模型，整批结束后合并弹出一个报错弹窗
  final _waveFailedModels = <String>{};
  var _isErrorDialogOpen = false;
  final _queue = <String>[];
  var _running = 0;

  late final Map<String, String> _displayNames;
  late final List<String> _models;

  ProviderDetailActions get _actions =>
      widget.ref.read(providerDetailActionsProvider);

  @override
  void initState() {
    super.initState();
    _displayNames =
        widget.ref.read(appSettingsProvider).value?.modelDisplayNames ??
            const {};
    // 与模型 Tab 一致，按显示名排序
    _models = List.of(widget.provider.visibleModels)
      ..sort((a, b) => _sortName(a).compareTo(_sortName(b)));
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  String _displayNameFor(String modelId) {
    return resolveCustomModelDisplayName(
          _displayNames,
          modelId,
          providerId: widget.provider.id,
        ) ??
        '';
  }

  String _labelFor(String modelId) {
    final name = _displayNameFor(modelId);
    return name.isNotEmpty ? name : modelId;
  }

  String _sortName(String modelId) {
    final name = _displayNameFor(modelId);
    return (name.isEmpty ? modelId : name).toLowerCase();
  }

  List<String> get _filteredModels {
    if (_searchQuery.isEmpty) return _models;
    return _models.where((m) {
      final name = _displayNameFor(m);
      return m.toLowerCase().contains(_searchQuery) ||
          name.toLowerCase().contains(_searchQuery);
    }).toList();
  }

  void _enqueue(Iterable<String> modelIds) {
    setState(() {
      for (final modelId in modelIds) {
        final state = _states[modelId];
        if (state == _ModelTestState.queued ||
            state == _ModelTestState.loading) {
          continue;
        }
        _queue.add(modelId);
        _states[modelId] = _ModelTestState.queued;
        _errors.remove(modelId);
        _waveFailedModels.remove(modelId);
      }
    });
    _pump();
  }

  void _pump() {
    while (_running < _maxConcurrentTests && _queue.isNotEmpty) {
      final modelId = _queue.removeAt(0);
      _running++;
      setState(() => _states[modelId] = _ModelTestState.loading);
      unawaited(
        _runTest(modelId).whenComplete(() {
          _running--;
          if (mounted) {
            _pump();
            _maybeShowWaveErrors();
          }
        }),
      );
    }
  }

  void _maybeShowWaveErrors() {
    if (_running > 0 ||
        _queue.isNotEmpty ||
        _waveFailedModels.isEmpty ||
        _isErrorDialogOpen ||
        !mounted) {
      return;
    }
    final failed = _models
        .where((m) => _waveFailedModels.contains(m) && _errors.containsKey(m))
        .toList();
    _waveFailedModels.clear();
    if (failed.isEmpty) return;
    unawaited(_showErrorDialog(failed));
  }

  Future<void> _showAllErrors() async {
    if (_isErrorDialogOpen) return;
    final failed = _models.where(_errors.containsKey).toList();
    if (failed.isEmpty) return;
    await _showErrorDialog(failed);
  }

  Future<void> _showErrorDialog(List<String> modelIds) async {
    if (_isErrorDialogOpen || !mounted) return;
    final entries = <({String label, String error})>[
      for (final modelId in modelIds)
        if (_errors[modelId] case final error?)
          (label: _labelFor(modelId), error: error),
    ];
    if (entries.isEmpty) return;

    final groups = groupModelTestErrors(entries);
    final title = entries.length == 1
        ? '测试失败'
        : '测试失败 (${entries.length})';

    _isErrorDialogOpen = true;
    try {
      await showMeoTalkDialog(
        context: context,
        title: title,
        titleActionText: '复制',
        onTitleAction: () => _copyError(formatModelTestErrorsForCopy(groups)),
        showCancelButton: false,
        confirmText: '知道了',
        content: _ModelTestErrorDialogContent(groups: groups),
      );
    } finally {
      _isErrorDialogOpen = false;
    }
  }

  Future<void> _runTest(String modelId) async {
    try {
      await _actions.testModel(
        provider: widget.provider,
        apiKey: widget.apiKey,
        modelId: modelId,
      );
      if (mounted) setState(() => _states[modelId] = _ModelTestState.success);
    } on UnsupportedError {
      if (mounted) {
        setState(() => _states[modelId] = _ModelTestState.unsupported);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _states[modelId] = _ModelTestState.failure;
          _errors[modelId] = describeModelTestError(
            error,
            apiKey: widget.apiKey,
          );
          _waveFailedModels.add(modelId);
        });
      }
    }
  }

  Future<void> _copyError(String error) async {
    await Clipboard.setData(ClipboardData(text: error));
    if (mounted) MoeToast.success(context, '已复制失败原因');
  }

  void _testAll() {
    HapticFeedback.lightImpact();
    _enqueue(_filteredModels);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.moeColors;
    final filtered = _filteredModels;
    final success =
        _states.values.where((s) => s == _ModelTestState.success).length;
    final failure =
        _states.values.where((s) => s == _ModelTestState.failure).length;
    final allBusy = filtered.every(
      (m) =>
          _states[m] == _ModelTestState.queued ||
          _states[m] == _ModelTestState.loading,
    );

    return MoeBottomSheet(
      title: '测试模型',
      showCloseButton: true,
      titleTrailing: TextButton(
        style: withoutHoverFeedback(
          TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            minimumSize: const Size(44, 44),
          ),
        ),
        onPressed: filtered.isEmpty || allBusy ? null : _testAll,
        child: Text(
          '全部测试',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 15,
            color: colors.primary,
            fontFamily: Theme.of(context).textTheme.bodyMedium?.fontFamily,
          ),
        ),
      ),
      footer: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '已测 ${success + failure}/${_models.length} · 成功 $success · 失败 $failure\n'
            '绘图、语音模型会真实生成一次，可能计费',
            textAlign: TextAlign.center,
            style: TextStyle(color: colors.textSecondary, fontSize: 13),
          ),
          if (failure > 0) ...[
            const SizedBox(height: 6),
            TextButton(
              style: withoutHoverFeedback(
                TextButton.styleFrom(
                  foregroundColor: colors.toastError,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
              onPressed: _showAllErrors,
              child: Text(
                '查看报错 ($failure)',
                style: const TextStyle(fontSize: 13),
              ),
            ),
          ],
        ],
      ),
      child: CustomScrollView(
        shrinkWrap: true,
        slivers: [
          SliverToBoxAdapter(
            child: MoeSearchField(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
              controller: _searchCtrl,
              hintText: '搜索模型',
              onChanged: (value) => setState(() {
                _searchQuery = value.toLowerCase().trim();
              }),
            ),
          ),
          if (filtered.isEmpty)
            const SliverToBoxAdapter(
              child: MoeEmptyState(
                icon: Icons.search_off,
                title: '未找到匹配的模型',
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
              sliver: SliverList(
                delegate: SliverChildBuilderDelegate((context, index) {
                  final modelId = filtered[index];
                  return MoeSettingsRow(
                    label: _labelFor(modelId),
                    trailingType: MoeSettingsRowTrailing.custom,
                    trailing: _buildStateIcon(_states[modelId], colors),
                    showDivider: index < filtered.length - 1,
                    onTap: () => _enqueue([modelId]),
                  );
                }, childCount: filtered.length),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildStateIcon(_ModelTestState? state, MoeColors colors) {
    switch (state) {
      case null:
        return const SizedBox(width: 24, height: 24);
      case _ModelTestState.queued:
        return Icon(Icons.schedule, size: 20, color: colors.muted);
      case _ModelTestState.loading:
        return SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: colors.primary,
          ),
        );
      case _ModelTestState.success:
        return const Icon(
          Icons.check_circle,
          size: 20,
          color: Color(0xFF4CAF50),
        );
      case _ModelTestState.failure:
        return const Icon(Icons.cancel, size: 20, color: Color(0xFFE53935));
      case _ModelTestState.unsupported:
        return Tooltip(
          message: '暂不支持测试此类模型',
          child: Icon(Icons.remove_circle_outline, size: 20, color: colors.muted),
        );
    }
  }
}

/// 合并报错弹窗内容：相同报错的模型归为一组，完整显示报错文本并支持划选。
class _ModelTestErrorDialogContent extends StatelessWidget {
  const _ModelTestErrorDialogContent({required this.groups});

  final List<ModelTestErrorGroup> groups;

  @override
  Widget build(BuildContext context) {
    final colors = context.moeColors;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < groups.length; i++) ...[
          if (i > 0) const SizedBox(height: 12),
          Text(
            groups[i].labels.join('、'),
            style: TextStyle(
              fontSize: 14,
              fontWeight: MoeFontWeights.emphasis,
              color: colors.text,
            ),
          ),
          const SizedBox(height: 6),
          MoeContentSurface(
            radius: 12,
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: SizedBox(
              width: double.infinity,
              child: SelectableText(
                groups[i].error,
                style: TextStyle(
                  fontSize: 13.5,
                  height: 1.5,
                  color: colors.text,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// 按相同报错合并后的分组。
@visibleForTesting
class ModelTestErrorGroup {
  const ModelTestErrorGroup({required this.labels, required this.error});

  final List<String> labels;
  final String error;
}

/// 将多个失败模型的报错按完全相同的错误文本分组，保留首次出现顺序。
@visibleForTesting
List<ModelTestErrorGroup> groupModelTestErrors(
  List<({String label, String error})> entries,
) {
  final grouped = <String, List<String>>{};
  for (final entry in entries) {
    grouped.putIfAbsent(entry.error, () => <String>[]).add(entry.label);
  }
  return grouped.entries
      .map((e) => ModelTestErrorGroup(labels: e.value, error: e.key))
      .toList();
}

/// 生成供剪贴板复制的完整报错文本。
@visibleForTesting
String formatModelTestErrorsForCopy(List<ModelTestErrorGroup> groups) {
  return groups.map((g) => '${g.labels.join('、')}\n${g.error}').join('\n\n');
}

/// 把测活异常整理成可读的一句：抹掉密钥，去掉层层包裹的异常前缀，压成单行。
/// 弹窗中完整展示并支持复制；极长的响应体（如整页 HTML）才截断。
@visibleForTesting
String describeModelTestError(Object error, {String apiKey = ''}) {
  const maxLength = 2000;
  var text = error.toString();
  final key = apiKey.trim();
  if (key.isNotEmpty) text = text.replaceAll(key, '[redacted]');
  text = redactSecretsInText(text);
  final prefix = RegExp(
    r'^\s*(?:Exception|StateError|Bad state|TtsException|模型测试失败)\s*[:：]\s*',
  );
  while (prefix.hasMatch(text)) {
    text = text.replaceFirst(prefix, '');
  }
  text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (text.isEmpty) return '未知错误';
  return text.length > maxLength ? '${text.substring(0, maxLength)}…' : text;
}

/// 模型测试状态
enum _ModelTestState { queued, loading, success, failure, unsupported }
