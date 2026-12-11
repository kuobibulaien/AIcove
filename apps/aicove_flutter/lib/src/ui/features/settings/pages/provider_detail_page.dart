/// ProviderDetailPage - 供应商详情页
///
/// 显示和编辑单个供应商的配置和模型列表。
///
/// 设计特点：
/// - 顶部：品牌头像 + 名称 + 能力标签
/// - 底部双 Tab：「配置」+「模型」
/// - 操作按钮：测试连接、删除
///
/// 更新记录：
/// - 2026-01-21: 创建供应商详情页
library;

export 'multi_key_manager_page.dart' show MultiKeyManagerPage;

import 'dart:collection';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:aicove_flutter/src/ui/shared/animations/parallax_slide_page_route.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../features/settings/app_settings.dart';
import '../../../../features/settings/provider_detail/provider_detail_actions.dart';
import '../../../../features/settings/provider_detail/provider_detail_support.dart';
import '../../../theme/tokens.dart';
import '../../../shared/widgets/index.dart';
import '../widgets/model_row_tile.dart';
import '../widgets/model_picker_sheet.dart';
import '../widgets/model_test_sheet.dart';
import 'multi_key_manager_page.dart';
import '../../../../core/api/image_providers/comfyui_workflow.dart';
import '../../../../core/api/providers/provider_extra_body.dart';
import '../widgets/provider_extra_body_editor.dart';
import '../widgets/tts_request_template_editor.dart';
import '../widgets/provider_asr_settings_group.dart';
import '../../../../features/voice_call/domain/asr_request_format.dart';
import '../widgets/fish_audio_provider_notice.dart';
import '../../../../features/plugins/tts/tts_request_format.dart';

/// 供应商详情页
class ProviderDetailPage extends ConsumerStatefulWidget {
  const ProviderDetailPage({super.key, required this.providerId});

  /// 供应商 ID
  final String providerId;

  @override
  ConsumerState<ProviderDetailPage> createState() => _ProviderDetailPageState();
}

class _ProviderDetailPageState extends ConsumerState<ProviderDetailPage>
    with MoeAutoSaveState<ProviderDetailPage> {
  int _tabIndex = 0;
  final PageController _pageController = PageController();

  // 配置表单
  late TextEditingController _nameController;
  late TextEditingController _urlController;
  late TextEditingController _pathController;
  late TextEditingController _keyController;
  late FocusNode _nameFocusNode;
  late FocusNode _urlFocusNode;
  late FocusNode _pathFocusNode;
  late FocusNode _keyFocusNode;

  bool _autoSaveReady = false;
  String _lastSavedName = '';
  String _lastSavedUrl = '';
  String _lastSavedPath = '';
  String _lastSavedKey = '';
  String? _cachedModelEntriesSignature;
  List<_ProviderModelEntry>? _cachedModelEntries;

  ProviderDetailActions get _actions => ref.read(providerDetailActionsProvider);

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController();
    _urlController = TextEditingController();
    _pathController = TextEditingController();
    _keyController = TextEditingController();
    _nameFocusNode = FocusNode();
    _urlFocusNode = FocusNode();
    _pathFocusNode = FocusNode();
    _keyFocusNode = FocusNode()..addListener(_selectAllKeyOnFocus);
    _restoreWarmCacheFromLoadedSettings();
  }

  /// 密钥框很窄、看不到整串：点进去时全选，粘贴即整串替换，避免新旧密钥拼在一起。
  void _selectAllKeyOnFocus() {
    if (!_keyFocusNode.hasFocus) return;
    // 等点击手势放好光标之后再全选，否则会被光标位置覆盖。
    // 用户已拖选或长按选出一段时不覆盖，只替换单纯的光标。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_keyFocusNode.hasFocus) return;
      final selection = _keyController.selection;
      if (selection.isValid && !selection.isCollapsed) return;
      if (_keyController.value.composing.isValid) return;
      final length = _keyController.text.length;
      _keyController.selection = TextSelection(
        baseOffset: 0,
        extentOffset: length,
      );
    });
  }

  @override
  void dispose() {
    _pageController.dispose();
    _nameController.dispose();
    _urlController.dispose();
    _pathController.dispose();
    _keyController.dispose();
    _nameFocusNode.dispose();
    _urlFocusNode.dispose();
    _pathFocusNode.dispose();
    _keyFocusNode.dispose();
    super.dispose();
  }

  void _restoreWarmCacheFromLoadedSettings() {
    final settings = ref.read(appSettingsProvider).valueOrNull;
    if (settings == null) return;
    final provider = settings.getProvider(widget.providerId);
    if (provider == null) return;
    _adoptWarmCacheIfAvailable(provider, settings.modelDisplayNames);
  }

  bool _adoptWarmCacheIfAvailable(
    ProviderAuth provider,
    Map<String, String> displayNames,
  ) {
    final signature = _buildProviderDetailWarmSignature(provider, displayNames);
    final cached = _ProviderDetailWarmCache.read(
      providerId: provider.id,
      signature: signature,
    );
    if (cached == null) return false;

    _cachedModelEntriesSignature = signature;
    _cachedModelEntries = cached.modelEntries;
    return true;
  }

  String _resolvePrimaryApiKey(ProviderAuth provider) {
    return _actions.resolvePrimaryApiKey(provider);
  }

  void _syncControllersFromProvider(ProviderAuth provider) {
    if (_autoSaveReady && (autoSave.pending || autoSave.saving)) return;
    final desiredName = provider.displayName ?? '';
    final desiredUrl = provider.apiBaseUrl;
    final desiredPath = resolveProviderDetailChatApiPath(provider);
    final desiredKey = _resolvePrimaryApiKey(provider);

    _syncControllerIfNotFocused(_nameController, _nameFocusNode, desiredName);
    _syncControllerIfNotFocused(_urlController, _urlFocusNode, desiredUrl);
    _syncControllerIfNotFocused(_pathController, _pathFocusNode, desiredPath);
    _syncControllerIfNotFocused(_keyController, _keyFocusNode, desiredKey);

    _lastSavedName = desiredName.trim();
    _lastSavedUrl = desiredUrl.trim();
    _lastSavedPath = desiredPath.trim();
    _lastSavedKey = desiredKey.trim();
    autoSave.configure(
      snapshot: () => moeAutoSaveSignature([
        _nameController.text,
        _urlController.text,
        _pathController.text,
        _keyController.text,
      ]),
      fields: [
        _nameController,
        _urlController,
        _pathController,
        _keyController,
      ],
      save: () async {
        final current = ref
            .read(appSettingsProvider)
            .valueOrNull
            ?.getProvider(widget.providerId);
        if (current == null) throw const FormatException('渠道不存在');
        await _autoSave(current);
      },
    );
    _autoSaveReady = true;
  }

  void _syncControllerIfNotFocused(
    TextEditingController controller,
    FocusNode focusNode,
    String value,
  ) {
    if (focusNode.hasFocus) return;
    if (controller.text == value) return;
    controller.value = controller.value.copyWith(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
      composing: TextRange.empty,
    );
  }

  void _scheduleAutoSave(ProviderAuth provider) => autoSave.changed();

  Future<void> _autoSave(ProviderAuth provider) async {
    final multiKeyEnabled = isProviderMultiKeyEnabled(provider);
    final name = _nameController.text.trim();
    final url = _urlController.text.trim();
    final path = _pathController.text.trim();
    final key = _keyController.text.trim();
    final hasChanges =
        name != _lastSavedName ||
        url != _lastSavedUrl ||
        path != _lastSavedPath ||
        (!multiKeyEnabled && key != _lastSavedKey);

    if (!hasChanges) return;

    await _actions.autoSaveProvider(
      provider: provider,
      displayName: name,
      apiBaseUrl: url,
      apiPath: path,
      apiKey: key,
    );
    _lastSavedName = name;
    _lastSavedUrl = url;
    _lastSavedPath = path;
    _lastSavedKey = key;
  }

  void _onTabChanged(int index) {
    setState(() => _tabIndex = index);
    _pageController.animateToPage(
      index,
      duration: kAnim,
      curve: Curves.easeOutCubic,
    );
  }

  void _onPageChanged(int index) {
    setState(() => _tabIndex = index);
  }

  String _extraBodySummary(ProviderAuth provider) {
    final keys = providerExtraBody(provider.customConfig).keys;
    if (keys.isEmpty) return '未设置';
    return keys.join('、');
  }

  String _priceMultiplierSummary(ProviderAuth provider) {
    final value = resolveProviderPriceMultiplier(provider);
    if ((value - 1.0).abs() < 1e-6) return '1.0x（原价）';
    final formatted = value
        .toStringAsFixed(3)
        .replaceFirst(RegExp(r'0+$'), '')
        .replaceFirst(RegExp(r'\.$'), '');
    return '${formatted}x';
  }

  Future<void> _editPriceMultiplier(ProviderAuth provider) async {
    final initial = resolveProviderPriceMultiplier(provider);
    final controller = TextEditingController(
      text: (initial - 1.0).abs() < 1e-6
          ? ''
          : initial
              .toStringAsFixed(3)
              .replaceFirst(RegExp(r'0+$'), '')
              .replaceFirst(RegExp(r'\.$'), ''),
    );
    const presets = <double>[0.2, 0.5, 1.0, 1.5, 2.0];

    await showMoeBottomSheet<void>(
      context: context,
      title: '渠道计费倍率',
      showCloseButton: true,
      builder: (context) => MoeAutoSaveForm(
        disposeFields: true,
        fields: [controller],
        snapshot: () => controller.text.trim(),
        save: () async {
          final text = controller.text.trim();
          if (text.isEmpty) {
            await _actions.savePriceMultiplier(provider, null);
            return;
          }
          final parsed = double.tryParse(text);
          if (parsed == null || !parsed.isFinite || parsed <= 0) {
            throw const FormatException('计费倍率请输入大于 0 的数字');
          }
          await _actions.savePriceMultiplier(provider, parsed);
        },
        builder: (context, setSheetState) {
          final colors = context.moeColors;
          final currentVal = double.tryParse(controller.text.trim()) ?? 1.0;
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '如果这家渠道按官方价打折或加倍计费（例如 0.5 倍率），填写后该渠道下所有模型都会自动按此倍率换算花费。',
                  style: TextStyle(fontSize: 13, height: 1.5, color: colors.muted),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final preset in presets)
                      MoeChoiceChip(
                        label: preset == 1.0 ? '1.0x 原价' : '${preset}x',
                        selected: (currentVal - preset).abs() < 1e-6 &&
                            (preset != 1.0 || controller.text.trim().isEmpty || controller.text.trim() == '1' || controller.text.trim() == '1.0'),
                        onTap: () {
                          setSheetState(() {
                            controller.text = preset == 1.0 ? '' : '$preset';
                          });
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                MoeTextField(
                  controller: controller,
                  label: '自定义倍率',
                  hint: '1.0（留空表示原价）',
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _editExtraBody(ProviderAuth provider) async {
    final extraBody = await showProviderExtraBodyEditor(
      context,
      provider.customConfig,
    );
    if (extraBody == null || !mounted) return;
    try {
      await _actions.saveExtraBody(provider, extraBody);
    } catch (error) {
      if (mounted) {
        MoeToast.show(context, '保存失败：$error', type: ToastType.error);
      }
    }
  }

  Future<void> _editTtsRequestTemplate(ProviderAuth provider) async {
    final template = await showTtsRequestTemplateEditor(
      context,
      provider.customConfig,
    );
    if (template == null || !mounted) return;
    try {
      await _actions.saveTtsRequestTemplate(provider, template);
    } catch (error) {
      if (mounted) {
        MoeToast.show(context, '保存失败：$error', type: ToastType.error);
      }
    }
  }

  Future<void> _testConnection(ProviderAuth provider) async {
    if (provider.visibleModels.isEmpty) {
      MoeToast.show(context, '当前渠道没有可用模型', type: ToastType.error);
      return;
    }

    final apiKey = _actions.resolvePrimaryApiKey(provider);
    if (apiKey.isEmpty &&
        !ComfyUIWorkflow.isProvider(provider.id, provider.customConfig)) {
      MoeToast.show(context, '请先配置可用 API Key', type: ToastType.error);
      return;
    }

    await showModelTestSheet(context, ref, provider: provider, apiKey: apiKey);
  }

  Future<void> _deleteProvider(ProviderAuth provider) async {
    final confirmed = await showMeoTalkDialog(
      context: context,
      title: '删除渠道',
      content: Text('确定要删除「${provider.displayName}」吗？此操作无法撤销。'),
      confirmText: '删除',
      cancelText: '取消',
    );
    if (confirmed == true && mounted) {
      await _actions.deleteProvider(provider.id);
      if (mounted) {
        Navigator.of(context).pop();
        MoeToast.show(context, '已删除');
      }
    }
  }

  Future<void> _toggleEnabled(ProviderAuth provider) async {
    await _actions.setProviderEnabled(provider, !provider.enabled);
    HapticFeedback.lightImpact();
  }

  Future<void> _toggleMultiKeyMode(ProviderAuth provider, bool enabled) async {
    await _actions.setProviderMultiKeyMode(provider, enabled: enabled);
    if (!mounted) return;
    MoeToast.show(context, enabled ? '已开启多 Key 模式' : '已关闭多 Key 模式');
  }

  Future<void> _openMultiKeyManager(ProviderAuth provider) async {
    await Navigator.of(context).push(
      ParallaxSlidePageRoute(
        page: MultiKeyManagerPage(providerId: provider.id),
      ),
    );
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _showRequestFormatSheet(ProviderAuth provider) async {
    final settings = ref.read(appSettingsProvider).valueOrNull;
    var selected = resolveProviderDetailRequestFormat(
      provider,
      settings: settings,
    );
    final availableFormats = ProviderDetailRequestFormat.forProvider(
      provider,
      settings: settings,
    );
    if (availableFormats.length <= 1) {
      return;
    }

    await showMoeBottomSheet(
      context: context,
      title: 'API 格式',
      showCloseButton: true,
      builder: (context) => MoeAutoSaveForm(
        snapshot: () => selected,
        save: () async {
          final format = selected;
          final nextPath = format.isTts
              ? ''
              : defaultProviderDetailChatApiPathForFormat(format);
          await _actions.updateRequestFormat(provider, format, nextPath);
          if (!mounted) return;
          _syncControllerIfNotFocused(
            _pathController,
            _pathFocusNode,
            nextPath,
          );
          _lastSavedPath = nextPath;
        },
        builder: (context, setSheetState) => Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 语音格式较多，超过 4 项或窄屏放不下时换行平铺，避免裁剪和滑动手势冲突。
              LayoutBuilder(
                builder: (context, constraints) {
                  final fits =
                      availableFormats.length <= 4 &&
                      constraints.maxWidth / availableFormats.length >= 84;
                  if (fits) {
                    return MoeSegmentedControl<ProviderDetailRequestFormat>(
                      value: selected,
                      segments: availableFormats
                          .map(
                            (e) => MoeSegment<ProviderDetailRequestFormat>(
                              value: e,
                              label: e.label,
                            ),
                          )
                          .toList(),
                      onChanged: (value) {
                        setSheetState(() => selected = value);
                      },
                    );
                  }
                  return Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final format in availableFormats)
                        MoeChoiceChip(
                          size: MoeChoiceChipSize.md,
                          label: format.label,
                          selected: format == selected,
                          onTap: () {
                            setSheetState(() => selected = format);
                          },
                        ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _onReorderModels(
    ProviderAuth provider,
    int oldIndex,
    int newIndex,
  ) async {
    if (oldIndex == newIndex) return;

    final visible = _resolveModelEntries(
      provider,
      ref.read(appSettingsProvider).value?.modelDisplayNames ??
          const <String, String>{},
    ).map((entry) => entry.modelId).toList(growable: false);

    // ReorderableListView 的 newIndex 需要调整
    if (newIndex > oldIndex) {
      newIndex -= 1;
    }

    final reordered = List<String>.from(visible);
    final item = reordered.removeAt(oldIndex);
    reordered.insert(newIndex, item);

    // 更新模型顺序
    await _actions.reorderModels(provider: provider, modelIds: reordered);
  }

  Future<void> _showAddCustomModelDialog(ProviderAuth provider) async {
    final fixedDefault = providerDefaultModelType(provider);
    var modelId = '';
    var displayName = '';
    var selectedType = fixedDefault ?? ModelType.chat;

    final confirmed = await showMeoTalkDialog(
      context: context,
      title: '添加自定义模型',
      content: _AddCustomModelDialogContent(
        fixedDefault: fixedDefault,
        initialType: selectedType,
        onModelIdChanged: (value) => modelId = value,
        onDisplayNameChanged: (value) => displayName = value,
        onTypeChanged: (type) => selectedType = type,
      ),
      confirmText: '添加',
      cancelText: '取消',
    );

    if (confirmed == true && mounted) {
      final trimmedModelId = modelId.trim();
      if (trimmedModelId.isEmpty) {
        MoeToast.show(context, '请输入模型 ID', type: ToastType.error);
        return;
      }

      final trimmedDisplayName = displayName.trim();

      // 添加自定义模型到供应商并同步写入指定用途
      await _actions.addCustomModel(
        provider: provider,
        modelId: trimmedModelId,
        displayName: trimmedDisplayName.isNotEmpty ? trimmedDisplayName : null,
        modelType: selectedType,
      );

      if (mounted) {
        MoeToast.show(context, '已添加模型: $trimmedModelId');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final settingsAsync = ref.watch(appSettingsProvider);
    final colors = context.moeColors;

    return settingsAsync.when(
      loading: () => MoePageScaffold(
        backgroundColor: colors.surface,
        appBar: const MoeAppBar(title: '渠道详情', showBackButton: true),
        body: const Center(child: MoeLoadingIndicator()),
      ),
      error: (e, _) => MoePageScaffold(
        backgroundColor: colors.surface,
        appBar: const MoeAppBar(title: '渠道详情', showBackButton: true),
        body: MoeEmptyState(title: '加载失败', description: e.toString()),
      ),
      data: (settings) {
        final provider = settings.providers.firstWhere(
          (p) => p.id == widget.providerId,
          orElse: () => const ProviderAuth(
            id: '',
            displayName: '',
            apiBaseUrl: '',
            apiKeys: [],
          ),
        );

        if (provider.id.isEmpty) {
          return const MoePageScaffold(
            appBar: MoeAppBar(title: '供应商详情'),
            body: MoeEmptyState(title: '供应商不存在'),
          );
        }

        _syncControllersFromProvider(provider);
        final modelEntries = _resolveModelEntries(
          provider,
          settings.modelDisplayNames,
        );

        return _buildContent(context, provider, colors, modelEntries);
      },
    );
  }

  Widget _buildContent(
    BuildContext context,
    ProviderAuth provider,
    MoeColors colors,
    List<_ProviderModelEntry> modelEntries,
  ) {
    const bottomBarPadding = EdgeInsets.fromLTRB(16, 10, 16, 12);
    const bottomTabsHeight = 80.0;
    const bottomTabsWidthFactor = 0.90;

    final safeBottom = MediaQuery.paddingOf(context).bottom;
    final bottomBarBaseHeight =
        safeBottom + bottomBarPadding.vertical + bottomTabsHeight;
    final configBottomPadding = bottomBarBaseHeight + MoeSpacing.xl;
    final modelsBottomPadding =
        bottomBarBaseHeight + MoeButtonSizes.md + MoeSpacing.sm + MoeSpacing.xl;

    return autoSavePage(
      MoePageScaffold(
        backgroundColor: colors.surface,
        // 让内容区域延伸到屏幕底部，这样底部控件才是真“悬浮”在列表上方，而不是用一整块背景把列表截断
        extendBody: true,
        // 固定底部切换框：键盘弹出时不把底部顶上去（与 kelivo 行为一致）
        resizeToAvoidBottomInset: false,
        appBar: MoeAppBar(
          title: '渠道详情',
          showBackButton: true,
          actions: [
            MoeIconButton(
              icon: Icons.speed_outlined,
              color: colors.text,
              tooltip: '测试模型',
              onTap: () => _testConnection(provider),
            ),
            MoeIconButton(
              icon: Icons.delete_outline,
              color: colors.text,
              tooltip: '删除',
              onTap: () => _deleteProvider(provider),
            ),
          ],
        ),
        body: Column(
          children: [
            const SizedBox(height: 8),
            // 顶部信息卡片 - 仍然使用 MoeSettingsGroup 包装以保持一致性
            MoeSettingsGroup(
              margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              padding: const EdgeInsets.all(12),
              children: [
                Row(
                  children: [
                    ProviderAvatar(
                      providerName: provider.displayName ?? provider.id,
                      size: ProviderAvatarSize.lg,
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            provider.displayName ?? provider.id,
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: MoeFontWeights.emphasis,
                              color: colors.text,
                            ),
                          ),
                          const SizedBox(height: 6),
                          CapabilityChips(
                            capabilities: provider.capabilities,
                            size: CapabilityChipSize.md,
                          ),
                        ],
                      ),
                    ),
                    MoeSwitch(
                      value: provider.enabled,
                      onChanged: (_) => _toggleEnabled(provider),
                    ),
                  ],
                ),
              ],
            ),

            const SizedBox(height: 8),

            // 内容区
            Expanded(
              child: PageView(
                controller: _pageController,
                onPageChanged: _onPageChanged,
                children: [
                  _buildConfigTab(
                    context,
                    provider,
                    colors,
                    bottomPadding: configBottomPadding,
                  ),
                  _buildModelsTab(
                    context,
                    provider,
                    colors,
                    modelEntries,
                    bottomPadding: modelsBottomPadding,
                  ),
                ],
              ),
            ),
          ],
        ),
        // 底部导航栏：透明背景悬浮
        bottomNavigationBar: SafeArea(
          top: false,
          child: Padding(
            padding: bottomBarPadding,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // 「获取 / 自定义模型」属于二级模型界面：只在模型 Tab 显示
                if (_tabIndex == 1) ...[
                  FractionallySizedBox(
                    widthFactor: 0.90,
                    child: Row(
                      children: [
                        Expanded(
                          child: _ActionButton(
                            icon: Icons.cloud_download_outlined,
                            label: '获取',
                            colors: colors,
                            onTap: () => showModelPickerSheet(
                              context,
                              ref,
                              providerId: provider.id,
                            ),
                          ),
                        ),
                        const SizedBox(width: MoeSpacing.sm),
                        Expanded(
                          child: _ActionButton(
                            icon: Icons.add,
                            label: '自定义模型',
                            colors: colors,
                            isPrimary: true,
                            onTap: () => _showAddCustomModelDialog(provider),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: MoeSpacing.sm),
                ],

                // 底部切换框：使用公共组件 MoeBottomTabs（高度与 kelivo 一致）
                MoeBottomTabs(
                  index: _tabIndex,
                  leftIcon: Icons.settings_outlined,
                  leftLabel: '配置',
                  rightIcon: Icons.list_alt_outlined,
                  rightLabel: '模型',
                  onSelect: _onTabChanged,
                  height: bottomTabsHeight,
                  widthFactor: bottomTabsWidthFactor,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildConfigTab(
    BuildContext context,
    ProviderAuth provider,
    MoeColors colors, {
    required double bottomPadding,
  }) {
    final multiKeyEnabled = isProviderMultiKeyEnabled(provider);
    final settings = ref.read(appSettingsProvider).valueOrNull;
    final requestFormat = resolveProviderDetailRequestFormat(
      provider,
      settings: settings,
    );
    final requestFormatOptions = ProviderDetailRequestFormat.forProvider(
      provider,
      settings: settings,
    );
    final isTtsProvider = ProviderDetailRequestFormat.isTtsProvider(provider);
    // 纯识别渠道的格式在「语音识别」分组里切，不显示对话／合成的 API 格式；
    // 关掉识别后恢复显示，好把渠道改回对话用。
    final isAsrOnlyProvider =
        AsrRequestFormat.ofConfig(provider.customConfig) != null &&
        provider.capabilities.isNotEmpty &&
        provider.capabilities.every((item) => item == ModelType.stt.value);
    final showChatApiPath =
        !isTtsProvider &&
        ((settings
                    ?.getProviderVisibleModelsByType(
                      provider.id,
                      type: ModelType.chat,
                    )
                    .isNotEmpty ??
                false) ||
            provider.capabilities.contains(ModelType.chat.value));

    // 因为 resizeToAvoidBottomInset: false，不需要监听键盘高度
    // 为底部悬浮操作区预留可滚动空间，避免内容被遮挡
    return SingleChildScrollView(
      padding: EdgeInsets.only(bottom: bottomPadding),
      child: Column(
        children: [
          MoeSettingsGroup(
            margin: const EdgeInsets.symmetric(horizontal: 16),
            title: '基础配置',
            children: [
              MoeSettingsRow(
                label: '显示名称',
                trailingType: MoeSettingsRowTrailing.custom,
                expandTrailing: true,
                trailing: TextField(
                  controller: _nameController,
                  focusNode: _nameFocusNode,
                  style: TextStyle(fontSize: 14, color: colors.text),
                  textAlign: TextAlign.end,
                  decoration: const MoeInputDecoration(
                    isDense: true,
                    contentPadding: EdgeInsets.zero,
                    hintText: '未设置',
                  ),
                  onChanged: (_) => _scheduleAutoSave(provider),
                ),
              ),
              MoeSettingsRow(
                label: '基础 URL',
                trailingType: MoeSettingsRowTrailing.custom,
                expandTrailing: true,
                trailing: TextField(
                  controller: _urlController,
                  focusNode: _urlFocusNode,
                  style: TextStyle(fontSize: 14, color: colors.text),
                  textAlign: TextAlign.end,
                  decoration: const MoeInputDecoration(
                    isDense: true,
                    contentPadding: EdgeInsets.zero,
                  ),
                  onChanged: (_) => _scheduleAutoSave(provider),
                ),
              ),
              if (showChatApiPath)
                MoeSettingsRow(
                  label: 'API 路径',
                  trailingType: MoeSettingsRowTrailing.custom,
                  expandTrailing: true,
                  trailing: TextField(
                    controller: _pathController,
                    focusNode: _pathFocusNode,
                    style: TextStyle(fontSize: 14, color: colors.text),
                    textAlign: TextAlign.end,
                    decoration: const MoeInputDecoration(
                      isDense: true,
                      contentPadding: EdgeInsets.zero,
                    ),
                    onChanged: (_) => _scheduleAutoSave(provider),
                  ),
                ),
              if (!multiKeyEnabled)
                MoeSettingsRow(
                  label: 'API Key',
                  trailingType: MoeSettingsRowTrailing.custom,
                  expandTrailing: true,
                  trailing: TextField(
                    controller: _keyController,
                    focusNode: _keyFocusNode,
                    style: TextStyle(fontSize: 14, color: colors.text),
                    textAlign: TextAlign.end,
                    obscureText: false,
                    decoration: const MoeInputDecoration(
                      isDense: true,
                      contentPadding: EdgeInsets.zero,
                      hintText: '未设置',
                    ),
                    onChanged: (_) => _scheduleAutoSave(provider),
                  ),
                ),
              if (provider.id == kFishAudioProviderId)
                FishAudioProviderNotice(
                  keyController: _keyController,
                  showKeyLink: !multiKeyEnabled,
                ),
            ],
          ),
          ProviderAsrSettingsGroup(
            key: ValueKey('asr_${provider.id}'),
            provider: provider,
            hasSpeechRecognitionModels:
                settings
                    ?.getProviderModelsByType(provider.id, type: ModelType.stt)
                    .isNotEmpty ??
                false,
            onSave: (values) =>
                _actions.saveCustomConfigValues(provider, values),
          ),
          if (requestFormat.value == TtsRequestFormat.customRest.value)
            MoeSettingsGroup(
              margin: const EdgeInsets.symmetric(horizontal: 16),
              title: '自定义 REST',
              children: [
                MoeSettingsRow(
                  label: '请求模板',
                  detailText:
                      provider.customConfig.containsKey(
                        TtsRequestFormat.customRestTemplateKey,
                      )
                      ? '已配置'
                      : '使用默认模板',
                  trailingType: MoeSettingsRowTrailing.chevron,
                  onTap: () => _editTtsRequestTemplate(provider),
                ),
              ],
            ),
          if (requestFormat == ProviderDetailRequestFormat.comfyui)
            MoeSettingsGroup(
              margin: const EdgeInsets.symmetric(horizontal: 16),
              title: 'ComfyUI',
              children: [
                const Padding(
                  padding: EdgeInsets.all(12),
                  child: Text(
                    'API Key 可留空。基础模型从服务端自动拉取；LoRA、采样器和自定义 JSON 工作流在绘图预设中配置。测试连接只检查服务，不执行生图。',
                  ),
                ),
              ],
            ),
          MoeSettingsGroup(
            margin: const EdgeInsets.symmetric(horizontal: 16),
            title: '高级信息',
            children: [
              if (!isAsrOnlyProvider)
                MoeSettingsRow(
                  label: 'API 格式',
                  trailingType: MoeSettingsRowTrailing.text,
                  detailText: requestFormat.label,
                  onTap: requestFormatOptions.length > 1
                      ? () => _showRequestFormatSheet(provider)
                      : null,
                ),
              MoeSettingsRow(
                label: '多 Key 模式',
                trailingType: MoeSettingsRowTrailing.custom,
                trailing: MoeSwitch(
                  value: multiKeyEnabled,
                  onChanged: (value) => _toggleMultiKeyMode(provider, value),
                ),
              ),
              if (multiKeyEnabled)
                MoeSettingsRow(
                  label: '多 Key 管理',
                  trailingType: MoeSettingsRowTrailing.chevron,
                  onTap: () => _openMultiKeyManager(provider),
                ),
              if (showChatApiPath)
                MoeSettingsRow(
                  label: '计费倍率',
                  detailText: _priceMultiplierSummary(provider),
                  trailingType: MoeSettingsRowTrailing.text,
                  onTap: () => _editPriceMultiplier(provider),
                ),
              if (showChatApiPath)
                MoeSettingsRow(
                  label: '额外请求参数',
                  detailText: _extraBodySummary(provider),
                  trailingType: MoeSettingsRowTrailing.text,
                  onTap: () => _editExtraBody(provider),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildModelsTab(
    BuildContext context,
    ProviderAuth provider,
    MoeColors colors,
    List<_ProviderModelEntry> modelEntries, {
    required double bottomPadding,
  }) {
    final visible = modelEntries;

    // 模型 Tab 时底部有额外按钮，动态预留更大的 padding
    return SingleChildScrollView(
      padding: EdgeInsets.only(left: 16, right: 16, bottom: bottomPadding),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 分组标题
          Padding(
            padding: const EdgeInsets.only(left: 4, top: 8, bottom: 8),
            child: Text(
              '模型列表 (${visible.length})',
              style: TextStyle(
                fontSize: 13,
                fontWeight: MoeFontWeights.emphasis,
                color: colors.textSecondary.withValues(alpha: 0.8),
              ),
            ),
          ),

          if (visible.isEmpty)
            MoeSettingsGroup(
              margin: EdgeInsets.zero,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  child: Center(
                    child: Text(
                      '暂无模型',
                      style: TextStyle(color: colors.muted, fontSize: 14),
                    ),
                  ),
                ),
              ],
            )
          else
            MoeSettingsGroup(
              margin: EdgeInsets.zero,
              padding: EdgeInsets.zero,
              children: [
                ReorderableListView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: visible.length,
                  onReorder: (oldIndex, newIndex) =>
                      _onReorderModels(provider, oldIndex, newIndex),
                  buildDefaultDragHandles: false,
                  proxyDecorator: (child, index, animation) {
                    return AnimatedBuilder(
                      animation: animation,
                      builder: (context, child) {
                        final t = Curves.easeInOut.transform(animation.value);
                        final scale = lerpDouble(1.0, 0.98, t) ?? 1.0;
                        return Transform.scale(
                          scale: scale,
                          child: Opacity(opacity: 0.95, child: child),
                        );
                      },
                      child: child,
                    );
                  },
                  itemBuilder: (context, index) {
                    return ReorderableDelayedDragStartListener(
                      key: ValueKey(visible[index].modelId),
                      index: index,
                      child: ModelRowTile(
                        providerId: provider.id,
                        model: visible[index].modelId,
                        displayName: visible[index].displayName,
                        copyOnLongPress: false,
                      ),
                    );
                  },
                ),
              ],
            ),
        ],
      ),
    );
  }

  List<_ProviderModelEntry> _resolveModelEntries(
    ProviderAuth provider,
    Map<String, String> displayNames,
  ) {
    final signature = _buildProviderDetailWarmSignature(provider, displayNames);
    if (_cachedModelEntriesSignature == signature &&
        _cachedModelEntries != null) {
      return _cachedModelEntries!;
    }

    final cached = _ProviderDetailWarmCache.read(
      providerId: provider.id,
      signature: signature,
    );
    if (cached != null) {
      _cachedModelEntriesSignature = signature;
      _cachedModelEntries = cached.modelEntries;
      return cached.modelEntries;
    }

    final entries = provider.visibleModels
        .map(
          (modelId) => _ProviderModelEntry(
            modelId: modelId,
            displayName:
                resolveCustomModelDisplayName(
                  displayNames,
                  modelId,
                  providerId: provider.id,
                ) ??
                '',
          ),
        )
        .toList(growable: false);

    _cachedModelEntriesSignature = signature;
    _cachedModelEntries = List<_ProviderModelEntry>.unmodifiable(entries);
    _ProviderDetailWarmCache.write(
      providerId: provider.id,
      signature: signature,
      modelEntries: _cachedModelEntries!,
    );
    return _cachedModelEntries!;
  }
}

String _buildProviderDetailWarmSignature(
  ProviderAuth provider,
  Map<String, String> displayNames,
) {
  final buffer = StringBuffer()
    ..write(provider.id)
    ..write('|')
    ..write(provider.displayName ?? '')
    ..write('|')
    ..write(provider.enabled ? '1' : '0')
    ..write('|')
    ..write(provider.visibleModels.length);
  for (final modelId in provider.visibleModels) {
    buffer
      ..write('|')
      ..write(modelId)
      ..write('=')
      ..write(
        resolveCustomModelDisplayName(
              displayNames,
              modelId,
              providerId: provider.id,
            ) ??
            '',
      );
  }
  return buffer.toString();
}

class _ProviderModelEntry {
  const _ProviderModelEntry({required this.modelId, required this.displayName});

  final String modelId;
  final String displayName;
}

class _ProviderDetailWarmCacheEntry {
  const _ProviderDetailWarmCacheEntry({
    required this.signature,
    required this.modelEntries,
  });

  final String signature;
  final List<_ProviderModelEntry> modelEntries;
}

class _ProviderDetailWarmCache {
  static const int _maxEntries = 8;
  static final LinkedHashMap<String, _ProviderDetailWarmCacheEntry> _entries =
      LinkedHashMap<String, _ProviderDetailWarmCacheEntry>();

  static _ProviderDetailWarmCacheEntry? read({
    required String providerId,
    required String signature,
  }) {
    final cached = _entries[providerId];
    if (cached == null || cached.signature != signature) {
      return null;
    }
    _entries.remove(providerId);
    _entries[providerId] = cached;
    return cached;
  }

  static void write({
    required String providerId,
    required String signature,
    required List<_ProviderModelEntry> modelEntries,
  }) {
    _entries.remove(providerId);
    _entries[providerId] = _ProviderDetailWarmCacheEntry(
      signature: signature,
      modelEntries: List<_ProviderModelEntry>.unmodifiable(modelEntries),
    );
    while (_entries.length > _maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  static void clear() {
    _entries.clear();
  }
}

@visibleForTesting
void debugClearProviderDetailWarmCache() {
  _ProviderDetailWarmCache.clear();
}

/// 操作按钮组件
class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.icon,
    required this.label,
    required this.colors,
    required this.onTap,
    this.isPrimary = false,
  });

  final IconData icon;
  final String label;
  final MoeColors colors;
  final VoidCallback onTap;
  final bool isPrimary;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: MoeButtonSurface(
        height: MoeButtonSizes.md,
        radius: MoeSmoothRadii.md,
        tintColor: isPrimary ? colors.primary : Colors.transparent,
        border: Border.all(
          color: isPrimary ? colors.primary : colors.border,
          width: 1,
        ),
        shadows: MoeShadows.soft,
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 18,
              color: isPrimary ? colors.text : colors.textSecondary,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 14,
                color: isPrimary ? colors.text : colors.textSecondary,
                fontWeight: isPrimary
                    ? MoeFontWeights.emphasis
                    : MoeFontWeights.normal,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 添加自定义模型弹窗内容，由独立 State 持有控制器，避免退场动画期间提前释放。
class _AddCustomModelDialogContent extends StatefulWidget {
  const _AddCustomModelDialogContent({
    required this.fixedDefault,
    required this.initialType,
    required this.onModelIdChanged,
    required this.onDisplayNameChanged,
    required this.onTypeChanged,
  });

  final ModelType? fixedDefault;
  final ModelType initialType;
  final ValueChanged<String> onModelIdChanged;
  final ValueChanged<String> onDisplayNameChanged;
  final ValueChanged<ModelType> onTypeChanged;

  @override
  State<_AddCustomModelDialogContent> createState() =>
      _AddCustomModelDialogContentState();
}

class _AddCustomModelDialogContentState
    extends State<_AddCustomModelDialogContent> {
  final _modelController = TextEditingController();
  final _displayNameController = TextEditingController();
  late ModelType _selectedType = widget.initialType;
  bool _manualTypePicked = false;

  @override
  void dispose() {
    _modelController.dispose();
    _displayNameController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        MoeTextField(
          controller: _modelController,
          label: '模型 ID',
          hint: '例如: gpt-4o-mini',
          autofocus: true,
          onChanged: (value) {
            widget.onModelIdChanged(value);
            if (_manualTypePicked || widget.fixedDefault != null) return;
            final inferred = ModelType.inferFromModelId(value);
            if (inferred != _selectedType) {
              setState(() => _selectedType = inferred);
              widget.onTypeChanged(inferred);
            }
          },
        ),
        const SizedBox(height: 12),
        MoeTextField(
          controller: _displayNameController,
          label: '显示名称（可选）',
          hint: '例如: GPT-4o Mini',
          onChanged: widget.onDisplayNameChanged,
        ),
        const SizedBox(height: 16),
        Text(
          '模型用途',
          style: TextStyle(
            fontSize: 13,
            fontWeight: MoeFontWeights.emphasis,
            color: context.moeColors.text,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: ModelType.values.map((type) {
            return MoeChoiceChip(
              label: type.label,
              icon: type.icon,
              size: MoeChoiceChipSize.sm,
              selected: type == _selectedType,
              onTap: () {
                setState(() {
                  _selectedType = type;
                  _manualTypePicked = true;
                });
                widget.onTypeChanged(type);
              },
            );
          }).toList(),
        ),
      ],
    );
  }
}
