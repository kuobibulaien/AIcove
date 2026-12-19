import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';

import 'package:aicove_agent_kernel/aicove_agent_kernel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../core/api/agent_api.dart';
import '../../../core/api/manga_prompt_sanitizer.dart';
import '../../../core/api/request_control.dart';
import '../../../core/api/image_providers/image_provider_adapter_factory.dart';
import '../../../core/api/image_providers/comfyui_workflow.dart';
import '../../../core/app_logger.dart';
import '../../../core/models/message_block.dart';
import '../../chat/domain/message.dart';
import '../../chat/domain/persona_prompt_codec.dart';
import '../../chat/id_gen.dart';
import '../../chat/services/chat_history_store.dart';
import '../../chat/services/image_dimension_probe/image_dimension_probe.dart';
import '../../chat/services/tts_fallback_notification.dart';
import '../../chat/services/chat_request_message_builder.dart';
import '../../../core/services/system_reminder_service.dart';
import '../../settings/app_settings.dart';
import '../../content_tags/domain/content_tag_registry.dart';
import '../../content_tags/domain/content_tag_scanner.dart';
import '../../content_tags/domain/content_tag_spec.dart';
import '../../agent_plugins/aicove_plugin.dart';
import '../domain/index.dart';
import '../plugin_content_tags.dart';
import 'image_agent_plugin.dart';
import '../prompts/builtin_prompt_packs.dart';
import '../prompts/plugin_prompt_resolution.dart';
import '../prompts/prompt_pack.dart';
import 'image_config.dart';
import 'drawing_parameters.dart';
import '../../../core/storage/app_data_directory.dart';

class ImagePlugin extends BasePlugin {
  /// 绘图插件拥有的语义标签与工具（ADR0044）。带属性的
  /// `<image source="history">` 是图片上下文记录，显示层不当作生图占位。
  static const contentTags = StaticContentTagProvider(
    providerId: 'image',
    tagSpecs: [
      ContentTagSpec(
        name: 'image',
        ownerId: 'image',
        display: ContentTagDisplay.image,
        displayRequiresBareTag: true,
      ),
    ],
    toolNames: {'draw_image', 'image_context'},
  );

  /// 快速模式生图标签：顶层、不带属性（带属性的是图片上下文记录）。
  /// 绘图插件、落库拆分与流式占位共用这一口径，保证生图事件与图片段对齐。
  static bool isInlineImageElement(ContentTagSegment segment) =>
      segment is ContentTagElement &&
      segment.spec.display == ContentTagDisplay.image &&
      !(segment.spec.displayRequiresBareTag && segment.hasAttributes);

  static const String internalImageContextRule =
      '<image source="history" ...>...</image> 是内部图片上下文记录，只供理解，不是发给用户的话，'
      '也不是新的生图指令，禁止原样输出这段标记。只有你当前这轮主动输出的普通 '
      '<image>提示词</image> 或稳定模式发送占位 <image></image> 才表示真的要发图。';

  static const int maxInlineImagesPerTurn = 8;

  static int _asyncJobSeq = 0;
  static int _imageRequestSeq = 0;
  static const _metadata = PluginMetadata(
    id: 'image',
    name: '绘图工具',
    description: '允许 AI 通过稳定工具调用或 <image> 直连生成图片',
    version: '1.0.0',
    author: 'AIcove Team',
    icon: Icons.brush_outlined,
    configSchema: {
      'selectedProviderId': ConfigField(
        type: ConfigFieldType.string,
        label: '绘图渠道',
      ),
      'selectedModelId': ConfigField(
        type: ConfigFieldType.string,
        label: '绘图模型',
      ),
      'defaultNegativePrompt': ConfigField(
        type: ConfigFieldType.string,
        label: '默认负面提示词',
      ),
      'defaultWidth': ConfigField(
        type: ConfigFieldType.integer,
        label: '默认宽度',
        defaultValue: 832,
      ),
      'defaultHeight': ConfigField(
        type: ConfigFieldType.integer,
        label: '默认高度',
        defaultValue: 1216,
      ),
      'defaultSteps': ConfigField(
        type: ConfigFieldType.integer,
        label: '默认步数',
        defaultValue: 28,
      ),
      'defaultGuidanceScale': ConfigField(
        type: ConfigFieldType.number,
        label: '默认提示词强度',
        defaultValue: 5.0,
      ),
      'defaultCount': ConfigField(
        type: ConfigFieldType.integer,
        label: '默认张数',
        defaultValue: 1,
      ),
      'timeoutSeconds': ConfigField(
        type: ConfigFieldType.integer,
        label: '超时时间 (秒)',
        defaultValue: 30,
      ),
    },
  );

  ImageConfig _config;
  final Ref _ref;

  final AppSettings? requestSettings;
  final bool isRequestSnapshot;

  /// Prompt pack of this request's drawing preset (ADR0092). Without one the
  /// factory pack matched to the current target is used.
  final ResolvedPromptPack? prompts;
  final String? postProcessor;

  ImagePlugin(
    this._config,
    this._ref, {
    this.requestSettings,
    this.isRequestSnapshot = false,
    this.prompts,
    this.postProcessor,
  }) : super(metadata: _metadata);

  ResolvedPromptPack get _prompts {
    final pack = prompts;
    if (pack != null) return pack;
    final settings = _settings;
    final target = settings == null ? null : _resolveTarget(settings);
    return ResolvedPromptPack(
      pack: PromptPackLibrary(builtins: kBuiltinPromptPacks).autoMatch(
        'image',
        target == null ? 'openai' : _resolveRequestProvider(target.provider),
        target?.modelId ?? '',
      ),
      automatic: true,
    );
  }

  String _effectivePostProcessor(String prompt, String provider, {String? saved}) {
    final mode = saved ?? postProcessor ?? prompts?.pack.postProcessor;
    if (mode == 'novelai_manga' || mode == 'moss_manga') return mode!;
    if (provider == 'novelai' && MangaPromptSanitizer.hasSections(prompt)) return 'novelai_manga';
    if (provider == 'comfyui' && _isMossSymbolicObject(_decodeInlineObject(prompt))) return 'moss_manga';
    return 'plain';
  }

  String _render(String scope) =>
      _prompts.render(scope, imagePromptVariables(_config));

  /// The request format and model the pack is matched against, or null
  /// when no target is configured.
  ({String format, String model})? promptTarget(AppSettings settings) {
    final target = _resolveTarget(settings);
    if (target == null) return null;
    return (
      format: _resolveRequestProvider(target.provider),
      model: target.modelId,
    );
  }

  AppSettings? get _settings =>
      requestSettings ?? _ref.read(appSettingsProvider).valueOrNull;
  Future<AppSettings> get _readySettings async =>
      requestSettings ?? await _ref.read(appSettingsProvider.future);

  // Local settings/storage should finish quickly; allow slow disks 30 seconds
  // per stage without charging queue waiting against a tool-wide deadline.
  Future<T> _runLocalImageStage<T>(Future<T> Function() body) async {
    final parent = RequestControl.cancellation;
    parent?.throwIfCancelled();
    final signal = KernelCancellation();
    if (parent != null) {
      unawaited(parent.whenCancelled.then((_) => signal.cancel()));
    }
    try {
      return await RequestControl.run(
        signal,
        body,
      ).timeout(const Duration(seconds: 30));
    } finally {
      // Also stop a timed-out native Future from starting later local work.
      signal.cancel();
    }
  }

  @override
  bool get enabled {
    return _settings?.imageGenerationEnabled ?? false;
  }

  /// Enabled and drawable: a usable channel resolves, or the config names
  /// one explicitly. A broken explicit binding stays usable so the draw
  /// fails loudly instead of being dropped; with nothing configured (a
  /// fresh install) the model gets no drawing tool or prompt.
  bool get isUsable {
    if (!enabled) return false;
    final settings = _settings;
    if (settings == null) return false;
    return _hasExplicitTarget || _resolveTarget(settings) != null;
  }

  bool get _hasExplicitTarget =>
      (_config.selectedModelId?.trim().isNotEmpty ?? false) ||
      (_config.selectedProviderId?.trim().isNotEmpty ?? false);

  @override
  AicovePlugin get agentPlugin => imageAgentPlugin(this);

  @override
  Future<void> onInitialize() async {
    await super.onInitialize();
    AppLogger.info('ImagePlugin', 'Image plugin initialized');
  }

  @override
  Future<void> onConfigChanged(Map<String, dynamic> newConfig) async {
    _config = ImageConfig.fromJson(newConfig);
  }

  /// All drawing tag instructions belong to the enabled drawing plugin.
  String? buildRequestSystemPrompt({
    required bool useFastRoute,
    bool hasInternalImageContext = false,
    bool hasFailureReminder = false,
  }) {
    if (!isUsable) return null;
    final parts = <String>[
      if (useFastRoute) buildInlineImageSystemPrompt(),
      if (hasInternalImageContext) internalImageContextRule,
      if (hasFailureReminder)
        const SystemReminderService().buildReminderSemanticsPrompt(),
    ];
    final prompt = parts.where((part) => part.trim().isNotEmpty).join('\n\n');
    return prompt.isEmpty ? null : prompt;
  }

  String? buildImageFailureReminderContent(List<Message> history) {
    if (!enabled) return null;
    Map<String, dynamic>? lastFailurePayload;
    for (final message in history) {
      final blocks = message.blocks;
      if (blocks == null || blocks.isEmpty) continue;
      for (final block in blocks) {
        if (block is! ToolBlock) continue;
        final payload =
            ChatRequestMessageBuilder.extractInternalImageContextPayloadFromToolBlock(
              block,
            );
        if (payload == null || !_isFailedImageContextPayload(payload)) {
          continue;
        }
        lastFailurePayload = payload;
      }
    }
    if (lastFailurePayload == null) {
      return null;
    }

    final fields = <SystemReminderField>[
      const SystemReminderField(name: 'image_generation_failed', value: 'true'),
    ];

    void addField(String name, Object? rawValue) {
      final value = rawValue?.toString().trim() ?? '';
      if (value.isEmpty) return;
      fields.add(SystemReminderField(name: name, value: value));
    }

    addField('image_generation_failure_reason', lastFailurePayload['reason']);
    addField(
      'image_generation_failure_raw_prompt',
      lastFailurePayload['raw_prompt'],
    );
    addField('image_generation_failure_prompt', lastFailurePayload['prompt']);

    return const SystemReminderService().buildReminderContent(
      SystemReminderPayload(fields: fields),
    );
  }

  bool _isFailedImageContextPayload(Map<String, dynamic> payload) {
    final status = payload['status']?.toString().trim().toLowerCase();
    return status == 'failed' || payload['generation_failed'] == true;
  }

  List<AITool> getTools() {
    if (!isUsable) return [];
    final settings = _settings;
    if (settings == null ||
        settings.callFlowSettings.mode == CallFlowMode.fast ||
        (!isRequestSnapshot && _resolveTarget(settings) == null)) {
      return [];
    }
    return [_drawImageTool];
  }

  /// Turns closed inline `<image>` elements into `image_generate` events and
  /// removes them; a request snapshot also records its drawing config.
  PluginProcessResult convertInlineImageTags(String text) {
    if (!enabled) {
      return PluginProcessResult(
        processedText: text,
        events: const [],
        contents: const [],
      );
    }

    final events = <PluginEvent>[];
    final remainingText = StringBuffer();
    final segments = firstPartyContentTagScanner.scan(text).toList();
    final reservedIds = <int>{};
    for (final segment in segments) {
      if (segment is ContentTagElement &&
          segment.closed &&
          isInlineImageElement(segment)) {
        final slot = _positiveSlotId(_decodeInlineObject(segment.inner)?['id']);
        if (slot != null) reservedIds.add(slot);
      }
    }
    final assignedIds = <int>{};
    var skippedImages = 0;
    for (final segment in segments) {
      if (segment is! ContentTagElement ||
          !segment.closed ||
          !isInlineImageElement(segment) ||
          segment.inner.isEmpty) {
        remainingText.write(segment.raw);
        continue;
      }
      var prompt = segment.inner.trim();
      if (prompt.isEmpty) {
        remainingText.write(segment.raw);
        continue;
      }
      final decoded = _decodeInlineObject(prompt);
      final moss = _isMossSymbolicObject(decoded);
      final explicitId = _positiveSlotId(decoded?['id']);
      if (_settings?.callFlowSettings.mode != CallFlowMode.fast &&
          decoded != null &&
          explicitId != null &&
          !moss &&
          (decoded['prompt']?.toString().trim() ?? '').isEmpty) {
        remainingText.write(segment.raw);
        continue;
      }
      if (events.length >= maxInlineImagesPerTurn) {
        skippedImages++;
        continue;
      }
      var slotId = explicitId ?? 1;
      if (explicitId == null || assignedIds.contains(slotId)) {
        while (reservedIds.contains(slotId) || assignedIds.contains(slotId)) {
          slotId++;
        }
      }
      assignedIds.add(slotId);
      if (moss) {
        prompt = jsonEncode({...decoded!}..remove('id'));
      }
      events.add(
        PluginEvent(
          pluginId: id,
          type: 'image_generate',
          data: <String, dynamic>{
            'id': slotId,
            'prompt': prompt,
            'tag': segment.raw,
            'markerStart': segment.start,
            'markerEnd': segment.end,
            if (isRequestSnapshot)
              'drawingConfig': {..._config.toJson(), if (prompts != null || postProcessor != null) 'postProcessor': postProcessor ?? prompts!.pack.postProcessor},
          },
        ),
      );
    }

    if (events.isEmpty) {
      return PluginProcessResult(
        processedText: text,
        events: const [],
        contents: const [],
      );
    }

    if (skippedImages > 0) {
      AppLogger.warning(
        'ImagePlugin',
        '单轮 <image> 超出上限，已跳过多余生图标签',
        metadata: {
          'limit': maxInlineImagesPerTurn,
          'skippedImages': skippedImages,
        },
      );
    }
    final processedText = _normalizeProcessedText(remainingText.toString());

    AppLogger.info(
      'ImagePlugin',
      '解析到 <image> 直连生图标签',
      metadata: {'events': events.length, 'textLength': text.length},
    );

    return PluginProcessResult(
      processedText: processedText,
      events: events,
      contents: const [],
    );
  }

  /// The `<image>` instructions, all from the prompt pack: rules, model
  /// syntax, parameter contract and the preset's own requirements.
  String buildInlineImageSystemPrompt() => _render(PromptScopes.imageInline);

  String? buildTagSemanticsPrompt() {
    if (!enabled) {
      return null;
    }
    final settings = _settings;
    if (settings == null ||
        settings.callFlowSettings.mode != CallFlowMode.fast ||
        (!isRequestSnapshot && _resolveTarget(settings) == null)) {
      return null;
    }
    return buildInlineImageSystemPrompt();
  }

  Future<InlineImageGenerationResult> regenerateImage(
    ImageGenerationSnapshot snapshot, {
    Iterable<ArtistPreset> knownArtistPresets = const [],
    String? overrideBasePrompt,
  }) async {
    final override = overrideBasePrompt?.trim() ?? '';
    final originalPrompt = snapshot.basePrompt ?? snapshot.prompt;
    if (override.isEmpty && originalPrompt.trim().isEmpty) {
      throw StateError('该图片尚未生成分镜提示词，请长按选择「改词重画」输入画面描述');
    }
    final settings = await _readySettings;
    if (!settings.imageGenerationEnabled) throw StateError('请先开启绘图插件');
    final target = _resolveTarget(settings);
    if (target == null ||
        target.provider.id != snapshot.providerId ||
        target.modelId != snapshot.modelId ||
        _resolveRequestProvider(target.provider) != snapshot.requestProvider) {
      throw StateError('原图渠道或模型已不可用，未改用默认参数');
    }
    final (originalBasePrompt, baseNegativePrompt) = _regenerationBasePrompts(
      snapshot,
      knownArtistPresets,
    );
    final overrideArgs = override.isEmpty
        ? <String, dynamic>{}
        : _inlineImageArguments(
            override,
            requestProvider: snapshot.requestProvider,
          );
    final basePrompt = override.isEmpty
        ? originalBasePrompt
        : (overrideArgs['prompt'] as String? ?? override).trim();
    if (basePrompt.isEmpty) {
      throw StateError('该图片尚未生成分镜提示词，请长按选择「改词重画」输入画面描述');
    }
    var dimensions = (width: snapshot.width, height: snapshot.height);
    if (override.isNotEmpty) {
      final normalized = DrawingParameters.resolve(_config, {
        'width': snapshot.width,
        'height': snapshot.height,
        if (overrideArgs.containsKey('width')) 'width': overrideArgs['width'],
        if (overrideArgs.containsKey('height'))
          'height': overrideArgs['height'],
      }, novelAi: snapshot.requestProvider == 'novelai');
      dimensions = (width: normalized.width, height: normalized.height);
      // Explicit dimensions win over inferred orientation; otherwise preserve
      // the original canvas area and only turn a portrait spread sideways.
      if (!overrideArgs.containsKey('width') &&
          !overrideArgs.containsKey('height') &&
          dimensions.width < dimensions.height &&
          _isDoublePageSpread(basePrompt)) {
        dimensions = (width: dimensions.height, height: dimensions.width);
      }
    }
    final artist = _config.selectedArtistPreset;
    final manga = _effectivePostProcessor(basePrompt, snapshot.requestProvider, saved: snapshot.postProcessor) == 'novelai_manga';
    final prompt = _composeArtistPrompt(
      basePrompt,
      manga ? MangaPromptSanitizer.positive(artist?.content ?? '', basePrompt) : artist?.content,
      requestProvider: snapshot.requestProvider,
    );
    final negativePrompt = _mergeNegativePrompts(
      manga ? MangaPromptSanitizer.negative(artist?.negativeContent ?? '') : artist?.negativeContent,
      manga ? MangaPromptSanitizer.negative(baseNegativePrompt ?? '') : baseNegativePrompt,
    );
    final parameters = snapshot.singleImageParameters;
    if (override.isNotEmpty) {
      if (parameters.containsKey('width')) {
        parameters['width'] = dimensions.width;
      }
      if (parameters.containsKey('height')) {
        parameters['height'] = dimensions.height;
      }
      if (parameters.containsKey('size')) {
        parameters['size'] = '${dimensions.width}x${dimensions.height}';
      }
    }
    // OpenAI-compatible channels apply these overrides after the normal fields.
    // Replace a saved duplicate, but never discard a different content override.
    for (final entry in {
      'prompt': snapshot.prompt,
      'negative_prompt': snapshot.negativePrompt,
    }.entries) {
      if (parameters.containsKey(entry.key)) {
        if (parameters[entry.key] != entry.value) {
          throw StateError('原图包含独立提示词覆盖，无法可靠替换画师串，原图已保留');
        }
        parameters[entry.key] = entry.key == 'prompt'
            ? prompt
            : negativePrompt ?? '';
      }
    }
    final saved = await _generateAndSaveImages(
      savedPostProcessor: snapshot.postProcessor,
      requestProvider: snapshot.requestProvider,
      providerId: snapshot.providerId,
      modelId: snapshot.modelId,
      prompt: prompt,
      negativePrompt: negativePrompt,
      basePrompt: basePrompt,
      baseNegativePrompt: baseNegativePrompt,
      width: dimensions.width,
      height: dimensions.height,
      count: 1,
      steps: snapshot.steps,
      guidanceScale: snapshot.guidanceScale,
      providerApiBase: target.provider.apiBaseUrl,
      providerApiKey: target.apiKey,
      customConfig: {
        ...target.provider.customConfig,
        'image_parameters': parameters,
        if (snapshot.requestProvider == 'comfyui') ...{
          ComfyUIWorkflow.modeKey: ComfyUIWorkflow.hasCustomWorkflow(parameters)
              ? ComfyUIWorkflow.customMode
              : ComfyUIWorkflow.standardMode,
          'comfyLoraName': null,
          'comfyLoraStrength': null,
          // Replay the original sampler; absent means the default/workflow value.
          ComfyUIWorkflow.samplerKey: parameters[ComfyUIWorkflow.samplerKey],
          ComfyUIWorkflow.schedulerKey:
              parameters[ComfyUIWorkflow.schedulerKey],
          if (parameters.containsKey('comfyWorkflow')) ...{
            'comfyWorkflow': parameters['comfyWorkflow'],
            'comfyBindings': parameters['comfyBindings'] ?? <String, dynamic>{},
            'comfyOutputNode': parameters['comfyOutputNode'] ?? '',
          } else ...{
            'comfyWorkflow': null,
            'comfyBindings': null,
            'comfyOutputNode': null,
            'comfyLoraName': parameters['comfyLoraName'],
            'comfyLoraStrength': parameters['comfyLoraStrength'] ?? 1.0,
          },
        },
      },
      overrideCustomConfig: true,
      requestSource: 'regenerate_image',
    );
    return InlineImageGenerationResult.success(
      localPath: saved.paths.first,
      localPaths: saved.paths,
      images: saved.images,
      rawPrompt: basePrompt,
      prompt: prompt,
      negativePrompt: negativePrompt,
      artistPresetName: artist?.name,
      artistPresetSource: artist == null ? 'none' : 'current_preset',
      generationSnapshot: saved.snapshot,
    );
  }

  (String, String?) _regenerationBasePrompts(
    ImageGenerationSnapshot snapshot,
    Iterable<ArtistPreset> knownArtists,
  ) {
    if (snapshot.basePrompt != null) {
      return (snapshot.basePrompt!, snapshot.baseNegativePrompt);
    }
    // Old snapshots only contain the combined prompt. Recover an exact known
    // prefix, including its negative prefix; never guess by splitting tags.
    final candidates = <(String, String?)>{};
    for (final artist in knownArtists) {
      final prefix = artist.content.trim();
      if (prefix.isEmpty || !snapshot.prompt.startsWith('$prefix, ')) continue;
      final base = snapshot.prompt.substring(prefix.length + 2);
      if (base.trim().isEmpty) continue;
      var negative = snapshot.negativePrompt;
      final artistNegative = artist.negativeContent.trim();
      if (artistNegative.isNotEmpty) {
        if (negative == artistNegative) {
          negative = null;
        } else if (negative?.startsWith('$artistNegative, ') ?? false) {
          negative = negative!.substring(artistNegative.length + 2);
        } else {
          continue;
        }
      }
      candidates.add((base, negative));
    }
    if (candidates.length == 1) return candidates.single;
    throw StateError('这张旧图未保存画师串分离信息，无法可靠替换画风。请用原画面提示词新生成一次');
  }

  ({int width, int height}) resolveInlineImageTargetDimensions({
    required String prompt,
    Map<String, dynamic>? drawingSnapshot,
  }) {
    try {
      final config = drawingSnapshot == null
          ? _config
          : ImageConfig.fromJson(drawingSnapshot);
      final settings = _settings;
      final target = settings == null
          ? null
          : ImagePlugin(
              config,
              _ref,
              requestSettings: settings,
            )._resolveTarget(settings);
      if (target == null) {
        const defaults = ImageConfig();
        return (width: defaults.defaultWidth, height: defaults.defaultHeight);
      }
      final provider = _resolveRequestProvider(target.provider);
      final args = _inlineImageArguments(prompt, requestProvider: provider);
      final parameters = DrawingParameters.resolve(
        config,
        args,
        novelAi: provider == 'novelai',
        supportsSamplingParameters: provider == 'comfyui',
      );
      return (width: parameters.width, height: parameters.height);
    } catch (_) {
      const defaults = ImageConfig();
      return (width: defaults.defaultWidth, height: defaults.defaultHeight);
    }
  }

  // Match the NovelAI spread vocabulary in agent_image_api_support.dart, with
  // Chinese equivalents for user-edited page descriptions.
  static bool _isDoublePageSpread(String prompt) => RegExp(
    r'(?:見開きページ|2ページ見開き|見開き)|(?:double-page spread|2-page spread|wide spread)|(?:跨页|跨頁|双页|雙頁|双开|雙開)',
    caseSensitive: false,
  ).hasMatch(prompt);

  static bool _isMossSymbolicObject(Object? value) =>
      value is Map &&
      value['layout'] is String &&
      value['items'] is List &&
      (value['items'] as List).any(
        (item) =>
            item is Map &&
            (item.containsKey('panel') || item.containsKey('slot')),
      );

  static Map<String, dynamic>? _decodeInlineObject(String value) {
    try {
      final decoded = jsonDecode(value);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } on FormatException {
      return null;
    }
  }

  static int? _positiveSlotId(Object? value) {
    final id = int.tryParse('$value');
    return id != null && id > 0 ? id : null;
  }

  static const _inlineParameterKeys = {
    'width',
    'height',
    'negative_prompt',
    'steps',
    'guidance_scale',
  };

  static Map<String, dynamic> _inlineImageArguments(
    String prompt, {
    String? requestProvider,
  }) {
    if (!RegExp(r'^\{\s*"').hasMatch(prompt.trim())) return {};
    final decoded = Map<String, dynamic>.from(jsonDecode(prompt) as Map);
    if (_isMossSymbolicObject(decoded)) {
      final parameters = <String, dynamic>{};
      decoded.remove('id');
      decoded.remove('status');
      for (final key in {..._inlineParameterKeys, 'count'}) {
        if (decoded.containsKey(key)) parameters[key] = decoded.remove(key);
      }
      return {...parameters, 'prompt': jsonEncode(decoded)};
    }
    return decoded;
  }

  String _composeArtistPrompt(
    String rawPrompt,
    String? artistPrompt, {
    required String requestProvider,
  }) {
    final prefix = artistPrompt?.trim() ?? '';
    if (prefix.isEmpty) return rawPrompt;
    if (requestProvider == 'comfyui') {
      Object? decoded;
      try {
        decoded = jsonDecode(rawPrompt);
      } on FormatException {
        // Plain-text ComfyUI prompts retain the normal prefix composition.
      }
      if (_isMossSymbolicObject(decoded)) {
        final object = Map<String, dynamic>.from(decoded as Map);
        final summary = object['summary'] is Map
            ? Map<String, dynamic>.from(object['summary'] as Map)
            : <String, dynamic>{};
        final caption = summary['caption'] is String
            ? summary['caption'] as String
            : '';
        return jsonEncode({
          ...object,
          'summary': {
            ...summary,
            'caption': _mergeNegativePrompts(prefix, caption),
          },
        });
      }
    }
    return '$prefix, $rawPrompt';
  }

  /// Captures replayable inputs before networking; never stores endpoint/key data.
  ImageGenerationSnapshot? buildPendingSnapshot({
    required String prompt,
    String? roleArtistPresetName,
    bool allowEmptyPrompt = false,
  }) {
    try {
      final settings = _settings;
      if (settings == null || !settings.imageGenerationEnabled) return null;
      final target = _resolveTarget(settings);
      if (target == null) return null;
      final requestProvider = _resolveRequestProvider(target.provider);
      if (requestProvider != 'comfyui' &&
          _isMossSymbolicObject(_decodeInlineObject(prompt))) {
        return null;
      }

      final args = _inlineImageArguments(
        prompt,
        requestProvider: requestProvider,
      );
      final rawPrompt = RegExp(r'^\{\s*"').hasMatch(prompt.trim())
          ? (args['prompt'] as String? ?? '').trim()
          : prompt.trim();
      if (rawPrompt.isEmpty && !allowEmptyPrompt) return null;
      final bundle = _buildPromptBundle(
        rawPrompt: rawPrompt,
        requestProvider: requestProvider,
        runtimeNegativePrompt: args['negative_prompt'] as String?,
        roleArtistPresetName: roleArtistPresetName,
      );
      final parameters = DrawingParameters.resolve(
        _config,
        args,
        novelAi: requestProvider == 'novelai',
        supportsSamplingParameters: requestProvider == 'comfyui',
      );
      final effectiveConfig = _effectiveCustomConfig(
        requestProvider,
        target.provider.customConfig,
        overrideCustomConfig: false,
        modelId: target.modelId,
      );
      return _buildGenerationSnapshot(
        requestProvider: requestProvider,
        providerId: target.provider.id,
        modelId: target.modelId,
        prompt: rawPrompt.isEmpty ? '' : bundle.prompt,
        negativePrompt: bundle.negativePrompt,
        basePrompt: bundle.rawPrompt,
        baseNegativePrompt: bundle.baseNegativePrompt,
        width: parameters.width,
        height: parameters.height,
        steps: parameters.steps,
        guidanceScale: parameters.guidanceScale,
        effectiveConfig: effectiveConfig,
      );
    } catch (_) {
      return null;
    }
  }

  Future<InlineImageGenerationResult> generateInlineImage({
    required String prompt,
    String? roleArtistPresetName,
  }) async {
    var rawPrompt = prompt.trim();
    var inlineArgs = <String, dynamic>{};
    var isMoss = false;
    // NovelAI weight syntax is not JSON. Preserve the ordinary argument
    // envelope's validation; symbolic MOSS objects are gated by the channel below.
    if (RegExp(r'^\{\s*"').hasMatch(rawPrompt)) {
      try {
        isMoss = _isMossSymbolicObject(_decodeInlineObject(rawPrompt));
        inlineArgs = _inlineImageArguments(rawPrompt);
        rawPrompt = (inlineArgs['prompt'] as String? ?? '').trim();
        isMoss =
            isMoss || _isMossSymbolicObject(_decodeInlineObject(rawPrompt));
      } catch (_) {
        return const InlineImageGenerationResult.failure('图片参数 JSON 格式不正确');
      }
    }
    if (rawPrompt.isEmpty) {
      return const InlineImageGenerationResult.failure('prompt is empty');
    }

    _ImageTarget? resolvedTarget;
    ImageGenerationSnapshot? pendingSnapshot;
    DrawingParameters? pendingParameters;
    try {
      final settings = await _readySettings;
      if (!settings.imageGenerationEnabled) {
        return const InlineImageGenerationResult.failure(
          'image plugin is disabled',
        );
      }

      resolvedTarget = _resolveTarget(settings);
      if (resolvedTarget == null) {
        return const InlineImageGenerationResult.failure(
          'no configured image provider/model in provider settings',
        );
      }

      final requestProvider = _resolveRequestProvider(resolvedTarget.provider);
      if (isMoss && requestProvider != 'comfyui') {
        return const InlineImageGenerationResult.failure(
          'MOSS 多格漫画排版仅支持 ComfyUI 渠道',
        );
      }
      final promptBundle = _buildPromptBundle(
        rawPrompt: rawPrompt,
        requestProvider: requestProvider,
        runtimeNegativePrompt: inlineArgs['negative_prompt'] as String?,
        roleArtistPresetName: roleArtistPresetName,
      );
      final parameters = DrawingParameters.resolve(
        _config,
        inlineArgs,
        novelAi: requestProvider == 'novelai',
        supportsSamplingParameters: requestProvider == 'comfyui',
      );
      pendingParameters = parameters;
      pendingSnapshot = buildPendingSnapshot(
        prompt: prompt,
        roleArtistPresetName: roleArtistPresetName,
      );
      final saved = await _generateAndSaveImages(
        requestProvider: requestProvider,
        providerId: resolvedTarget.provider.id,
        modelId: resolvedTarget.modelId,
        prompt: promptBundle.prompt,
        negativePrompt: promptBundle.negativePrompt,
        basePrompt: promptBundle.rawPrompt,
        baseNegativePrompt: promptBundle.baseNegativePrompt,
        width: parameters.width,
        height: parameters.height,
        count: parameters.count,
        steps: parameters.steps,
        guidanceScale: parameters.guidanceScale,
        providerApiBase: resolvedTarget.provider.apiBaseUrl,
        providerApiKey: resolvedTarget.apiKey,
        customConfig: resolvedTarget.provider.customConfig,
        requestSource: 'inline_image',
        flowMode: 'fast',
      );
      if (saved.paths.isEmpty) {
        return const InlineImageGenerationResult.failure(
          'provider returned no images',
        );
      }

      AppLogger.info(
        'ImagePlugin',
        '直连 <image> 生图完成',
        metadata: {
          'provider': resolvedTarget.provider.id,
          'model': resolvedTarget.modelId,
          'artistPresetName': promptBundle.artistPreset?.name,
        },
      );

      return InlineImageGenerationResult.success(
        localPath: saved.paths.first,
        localPaths: saved.paths,
        images: saved.images,
        generationSnapshot: saved.snapshot,
        rawPrompt: rawPrompt,
        prompt: promptBundle.prompt,
        negativePrompt: promptBundle.negativePrompt,
        artistPresetName: promptBundle.artistPreset?.name,
        artistPresetSource: promptBundle.artistPresetSource,
      );
    } catch (e) {
      AppLogger.warning(
        'ImagePlugin',
        '直连 <image> 生图失败',
        metadata: {
          'errorType': e.runtimeType.toString(),
          'selectedProviderId': _config.selectedProviderId,
          'selectedModelId': _config.selectedModelId,
          'resolvedProviderId': resolvedTarget?.provider.id,
          'resolvedModelId': resolvedTarget?.modelId,
        },
      );
      return InlineImageGenerationResult.failure(
        e.toString(),
        rawPrompt: rawPrompt,
        prompt: pendingSnapshot?.prompt,
        negativePrompt: pendingSnapshot?.negativePrompt,
        generationSnapshot: pendingSnapshot,
        width: pendingParameters?.width,
        height: pendingParameters?.height,
      );
    }
  }

  Future<String?> runDrawImageToolForDebug({
    required String prompt,
    String? negativePrompt,
    int? width,
    int? height,
  }) {
    return _handleDrawImage({
      'prompt': prompt,
      if (negativePrompt != null) 'negative_prompt': negativePrompt,
      'width': width ?? _config.defaultWidth,
      'height': height ?? _config.defaultHeight,
      '_aicove_flow_mode': 'settings_test',
    });
  }

  /// The tool's own text and the parameter guidance together; each field
  /// only points back to it.
  AITool get _drawImageTool => AITool(
    name: 'draw_image',
    managesDeadline: true,
    description: [
      _render(PromptScopes.imageToolDescription),
      _render(PromptScopes.imageToolParams),
    ].where((text) => text.isNotEmpty).join('\n\n'),
    parameters: {
      'id': const ToolParameter(
        type: 'number',
        description: '图片槽位的正整数编号，用于与正文中的编号锚点对齐。',
        required: false,
      ),
      'prompt': ToolParameter(
        type: 'string',
        description: _render(PromptScopes.imageToolPrompt),
        required: true,
      ),
      'negative_prompt': const ToolParameter(
        type: 'string',
        description: '负面提示词，可省略；写法见 prompt 的说明。',
        required: false,
      ),
      'width': const ToolParameter(
        type: 'number',
        description: '图片宽度（像素），取值见工具说明的参数部分。',
        required: false,
      ),
      'height': const ToolParameter(
        type: 'number',
        description: '图片高度（像素），取值见工具说明的参数部分。',
        required: false,
      ),
      'count': const ToolParameter(
        type: 'number',
        description: '生成张数，取值见工具说明的参数部分。',
      ),
      if (_settings != null && _supportsSamplingParameters(_settings!)) ...{
        'steps': const ToolParameter(
          type: 'number',
          description: '采样步数，取值见工具说明的参数部分。',
        ),
        'guidance_scale': const ToolParameter(
          type: 'number',
          description: '提示词强度，取值见工具说明的参数部分。',
        ),
      },
    },
    handler: _handleDrawImage,
  );

  Future<String?> _handleDrawImage(Map<String, dynamic> rawArgs) async {
    final args = Map<String, dynamic>.from(rawArgs);
    final asyncRequested = _readInternalBool(args.remove('_aicove_async'));
    final inheritedJobId = args.remove('_aicove_job_id')?.toString();
    final flowMode = (args.remove('_aicove_flow_mode') ?? '').toString().trim();
    final sessionId = (args.remove('_aicove_session_id') ?? '')
        .toString()
        .trim();
    final turnId = (args.remove('_aicove_turn_id') ?? '').toString().trim();
    final roleToolPresetName =
        (args.remove('_aicove_role_tool_preset_name') ?? '').toString().trim();
    final roleArtistPresetName =
        (args.remove('_aicove_role_artist_preset_name') ?? '')
            .toString()
            .trim();

    final rawPrompt = (args['prompt'] as String?)?.trim() ?? '';
    final parsedSlotId = int.tryParse('${args['id'] ?? ''}');
    final slotId = parsedSlotId != null && parsedSlotId > 0
        ? parsedSlotId
        : null;
    if (rawPrompt.isEmpty) {
      return jsonEncode({'success': false, 'error': 'prompt is empty'});
    }

    _ImageTarget? resolvedTarget;
    try {
      final settings = await _runLocalImageStage(() => _readySettings);
      if (!settings.imageGenerationEnabled) {
        return jsonEncode({
          'success': false,
          'error': 'image plugin is disabled',
        });
      }

      resolvedTarget = _resolveTarget(settings);
      if (resolvedTarget == null) {
        return jsonEncode({
          'success': false,
          'error': 'no configured image provider/model in provider settings',
        });
      }

      final promptBundle = _buildPromptBundle(
        rawPrompt: rawPrompt,
        requestProvider: _resolveRequestProvider(resolvedTarget.provider),
        runtimeNegativePrompt: (args['negative_prompt'] as String?)?.trim(),
        roleArtistPresetName: roleArtistPresetName,
      );
      final prompt = promptBundle.prompt;

      final parameters = DrawingParameters.resolve(
        _config,
        args,
        novelAi: _resolveRequestProvider(resolvedTarget.provider) == 'novelai',
        supportsSamplingParameters:
            _resolveRequestProvider(resolvedTarget.provider) == 'comfyui',
      );
      final width = parameters.width;
      final height = parameters.height;
      final steps = parameters.steps;
      final count = parameters.count;
      final guidanceScale = parameters.guidanceScale;
      final negativePrompt = promptBundle.negativePrompt;

      final requestProvider = _resolveRequestProvider(resolvedTarget.provider);
      final canRunAsync = asyncRequested && sessionId.isNotEmpty;
      if (canRunAsync) {
        final jobId = inheritedJobId ?? _nextAsyncJobId();
        AppLogger.info(
          'ImagePlugin',
          'Accepted async draw_image job',
          metadata: {
            'jobId': jobId,
            'sessionId': sessionId,
            'turnId': turnId,
            'flowMode': flowMode,
            'roleToolPreset': roleToolPresetName,
            'roleArtistPreset': roleArtistPresetName,
            'provider': resolvedTarget.provider.id,
            'model': resolvedTarget.modelId,
          },
        );
        unawaited(
          _runAsyncImageJob(
            jobId: jobId,
            sessionId: sessionId,
            turnId: turnId,
            flowMode: flowMode,
            providerId: resolvedTarget.provider.id,
            modelId: resolvedTarget.modelId,
            requestProvider: requestProvider,
            prompt: prompt,
            negativePrompt: negativePrompt,
            basePrompt: promptBundle.rawPrompt,
            baseNegativePrompt: promptBundle.baseNegativePrompt,
            width: width,
            height: height,
            count: count,
            steps: steps,
            guidanceScale: guidanceScale,
            providerApiBase: resolvedTarget.provider.apiBaseUrl,
            providerApiKey: resolvedTarget.apiKey,
            customConfig: resolvedTarget.provider.customConfig,
          ),
        );
        return jsonEncode({
          'success': true,
          'accepted': true,
          'status': 'pending',
          'job_id': jobId,
          if (slotId != null) 'id': slotId,
          'provider': resolvedTarget.provider.id,
          'model': resolvedTarget.modelId,
          'raw_prompt': rawPrompt,
          'prompt': prompt,
          'negative_prompt': negativePrompt,
          'artist_preset_name': promptBundle.artistPreset?.name,
          'artist_preset_source': promptBundle.artistPresetSource,
          if (promptBundle.artistPromptPrefix.isNotEmpty)
            'artist_prompt_prefix': promptBundle.artistPromptPrefix,
          if (promptBundle.artistNegativePrompt.isNotEmpty)
            'artist_negative_prompt': promptBundle.artistNegativePrompt,
          'image_count': 0,
          'message': 'image job accepted',
        });
      }

      final saved = await _generateAndSaveImages(
        requestProvider: requestProvider,
        providerId: resolvedTarget.provider.id,
        modelId: resolvedTarget.modelId,
        prompt: prompt,
        negativePrompt: negativePrompt,
        basePrompt: promptBundle.rawPrompt,
        baseNegativePrompt: promptBundle.baseNegativePrompt,
        width: width,
        height: height,
        count: count,
        steps: steps,
        guidanceScale: guidanceScale,
        providerApiBase: resolvedTarget.provider.apiBaseUrl,
        providerApiKey: resolvedTarget.apiKey,
        customConfig: resolvedTarget.provider.customConfig,
        requestSource: 'draw_image',
        flowMode: flowMode.isEmpty ? 'stable' : flowMode,
      );

      AppLogger.info(
        'ImagePlugin',
        'Image generated by tool',
        metadata: {
          'provider': resolvedTarget.provider.id,
          'model': resolvedTarget.modelId,
          'roleToolPreset': roleToolPresetName,
          'roleArtistPreset': roleArtistPresetName,
          'count': saved.paths.length,
        },
      );

      return jsonEncode({
        'success': true,
        'provider': resolvedTarget.provider.id,
        'model': resolvedTarget.modelId,
        if (slotId != null) 'id': slotId,
        'raw_prompt': rawPrompt,
        'prompt': prompt,
        'negative_prompt': negativePrompt,
        'artist_preset_name': promptBundle.artistPreset?.name,
        'artist_preset_source': promptBundle.artistPresetSource,
        if (promptBundle.artistPromptPrefix.isNotEmpty)
          'artist_prompt_prefix': promptBundle.artistPromptPrefix,
        if (promptBundle.artistNegativePrompt.isNotEmpty)
          'artist_negative_prompt': promptBundle.artistNegativePrompt,
        'images': [
          for (final image in saved.images)
            {
              if (slotId != null) 'id': slotId,
              'localPath': image.localPath,
              'width': image.width,
              'height': image.height,
              'caption': prompt,
              if (saved.snapshot != null)
                'generationSnapshot': saved.snapshot!.toJson(),
            },
        ],
        'message': 'image generated',
      });
    } catch (e) {
      AppLogger.warning(
        'ImagePlugin',
        'draw_image failed',
        metadata: {
          'error': e.toString(),
          'asyncRequested': asyncRequested,
          'flowMode': flowMode,
          'sessionId': sessionId,
          'turnId': turnId,
          'selectedProviderId': _config.selectedProviderId,
          'selectedModelId': _config.selectedModelId,
          'resolvedProviderId': resolvedTarget?.provider.id,
          'resolvedModelId': resolvedTarget?.modelId,
          'resolvedProviderApiBase': resolvedTarget?.provider.apiBaseUrl,
          'resolvedRequestProvider': resolvedTarget == null
              ? null
              : _resolveRequestProvider(resolvedTarget.provider),
        },
      );
      return jsonEncode({'success': false, 'error': e.toString()});
    }
  }

  Map<String, dynamic> _effectiveCustomConfig(
    String requestProvider,
    Map<String, dynamic> providerCustomConfig, {
    required bool overrideCustomConfig,
    required String modelId,
  }) {
    if (requestProvider != 'comfyui' || overrideCustomConfig) {
      return providerCustomConfig;
    }
    return _config.buildComfyCustomConfig(
      modelId: modelId,
      providerCustomConfig: providerCustomConfig,
    );
  }

  ImageGenerationSnapshot? _buildGenerationSnapshot({
    required String requestProvider,
    required String providerId,
    required String modelId,
    required String prompt,
    required String? negativePrompt,
    required String basePrompt,
    required String? baseNegativePrompt,
    required int width,
    required int height,
    required int steps,
    required double guidanceScale,
    required Map<String, dynamic> effectiveConfig,
    String? savedPostProcessor,
  }) {
    return ImageGenerationSnapshot.tryRead({
      'version': 1,
      'providerId': providerId,
      'modelId': modelId,
      'requestProvider': requestProvider,
      'prompt': prompt,
      'negativePrompt': negativePrompt,
      'width': width,
      'height': height,
      'steps': steps,
      'guidanceScale': guidanceScale,
      'basePrompt': basePrompt,
      'baseNegativePrompt': baseNegativePrompt,
      'postProcessor': _effectivePostProcessor(basePrompt, requestProvider, saved: savedPostProcessor),
      'customParameters': requestProvider == 'comfyui'
          ? {
              for (final key in [
                'comfyWorkflow',
                'comfyBindings',
                'comfyOutputNode',
                'comfyLoraName',
                'comfyLoraStrength',
                ComfyUIWorkflow.samplerKey,
                ComfyUIWorkflow.schedulerKey,
              ])
                if (effectiveConfig[key] != null) key: effectiveConfig[key],
            }
          : effectiveConfig['image_parameters'] ?? <String, dynamic>{},
    });
  }

  Future<_SavedImages> _generateAndSaveImages({
    required String requestProvider,
    required String providerId,
    required String modelId,
    required String prompt,
    required String? negativePrompt,
    required int width,
    required int height,
    required int count,
    required int steps,
    required double guidanceScale,
    required String providerApiBase,
    required String providerApiKey,
    required Map<String, dynamic> customConfig,
    required String basePrompt,
    required String? baseNegativePrompt,
    required String requestSource,
    bool overrideCustomConfig = false,
    String? flowMode,
    String? savedPostProcessor,
  }) async {
    final effectiveConfig = _effectiveCustomConfig(
      requestProvider,
      customConfig,
      modelId: modelId,
      overrideCustomConfig: overrideCustomConfig,
    );
    final requestId = _nextImageRequestId();
    final metadata = <String, dynamic>{
      'requestId': requestId,
      'requestSource': requestSource,
      if (flowMode != null && flowMode.trim().isNotEmpty)
        'flowMode': flowMode.trim(),
      'providerId': providerId,
      'requestProvider': requestProvider,
      'modelId': modelId,
      'promptLength': prompt.length,
      'negativePromptLength': negativePrompt?.length ?? 0,
      'width': width,
      'height': height,
      'count': count,
      'steps': steps,
      'guidanceScale': guidanceScale,
      'timeoutSeconds': _config.timeoutSeconds,
    };
    final snapshot = _buildGenerationSnapshot(
      requestProvider: requestProvider,
      providerId: providerId,
      modelId: modelId,
      prompt: prompt,
      negativePrompt: negativePrompt,
      basePrompt: basePrompt,
      baseNegativePrompt: baseNegativePrompt,
      width: width,
      height: height,
      steps: steps,
      guidanceScale: guidanceScale,
      effectiveConfig: effectiveConfig,
      savedPostProcessor: savedPostProcessor,
    );
    AppLogger.info('ImagePlugin', '图片生成请求开始', metadata: metadata);
    final client = AgentApiClient(
      timeout: Duration(seconds: _config.timeoutSeconds),
    );
    late final ImageGenerationResult result;
    try {
      result = await client.generateImage(
        provider: requestProvider,
        model: modelId,
        prompt: prompt,
        negativePrompt: negativePrompt,
        width: width,
        height: height,
        count: count,
        steps: steps,
        guidanceScale: guidanceScale,
        providerApiBase: providerApiBase,
        providerApiKey: providerApiKey,
        customConfig: effectiveConfig,
        requestId: requestId,
        requestSource: requestSource,
        flowMode: flowMode,
      );
    } catch (e) {
      AppLogger.warning(
        'ImagePlugin',
        '图片生成请求失败',
        metadata: {...metadata, 'errorType': e.runtimeType.toString()},
      );
      rethrow;
    }

    if (result.images.isEmpty) {
      AppLogger.warning('ImagePlugin', '图片生成请求返回空结果', metadata: metadata);
      throw StateError('provider returned no images');
    }

    AppLogger.info(
      'ImagePlugin',
      '图片生成请求成功',
      metadata: {...metadata, 'imageCount': result.images.length},
    );

    return _SavedImages(
      await _runLocalImageStage(
        () => _saveImages(
          bytesList: result.images,
          providerId: providerId,
          modelId: modelId,
        ),
      ),
      snapshot,
    );
  }

  Future<void> _runAsyncImageJob({
    required String jobId,
    required String sessionId,
    required String turnId,
    required String flowMode,
    required String providerId,
    required String modelId,
    required String requestProvider,
    required String prompt,
    required String? negativePrompt,
    required int width,
    required int height,
    required int count,
    required int steps,
    required double guidanceScale,
    required String providerApiBase,
    required String providerApiKey,
    required Map<String, dynamic> customConfig,
    required String basePrompt,
    required String? baseNegativePrompt,
  }) async {
    try {
      final saved = await _generateAndSaveImages(
        requestProvider: requestProvider,
        providerId: providerId,
        modelId: modelId,
        prompt: prompt,
        negativePrompt: negativePrompt,
        basePrompt: basePrompt,
        baseNegativePrompt: baseNegativePrompt,
        width: width,
        height: height,
        count: count,
        steps: steps,
        guidanceScale: guidanceScale,
        providerApiBase: providerApiBase,
        providerApiKey: providerApiKey,
        customConfig: customConfig,
        requestSource: 'draw_image_async',
        flowMode: flowMode.isEmpty ? 'fast' : flowMode,
      );

      await _appendGeneratedImagesToConversation(
        sessionId: sessionId,
        prompt: prompt,
        localPaths: saved.paths,
        images: saved.images,
        generationSnapshot: saved.snapshot,
      );
      AppLogger.info(
        'ImagePlugin',
        'Async draw_image job completed',
        metadata: {
          'jobId': jobId,
          'sessionId': sessionId,
          'turnId': turnId,
          'provider': providerId,
          'model': modelId,
          'count': saved.paths.length,
        },
      );
    } catch (e) {
      AppLogger.warning(
        'ImagePlugin',
        'Async draw_image job failed',
        metadata: {
          'jobId': jobId,
          'sessionId': sessionId,
          'turnId': turnId,
          'provider': providerId,
          'model': modelId,
          'error': e.toString(),
        },
      );
      _ref
          .read(ttsFallbackNotificationServiceProvider)
          .notifyImageFailure(
            conversationId: sessionId,
            turnId: turnId.isEmpty ? jobId : turnId,
          );
    }
  }

  Future<void> _appendGeneratedImagesToConversation({
    required String sessionId,
    required String prompt,
    required List<String> localPaths,
    required List<GeneratedImageFile> images,
    ImageGenerationSnapshot? generationSnapshot,
  }) async {
    if (localPaths.isEmpty || sessionId.isEmpty) return;
    final now = DateTime.now();
    final appended = <Message>[
      for (final image in images)
        () {
          final messageId = genId('img');
          return Message.fromBlocks(
            id: messageId,
            role: 'assistant',
            blocks: [
              ImageBlock(
                messageId: messageId,
                localPath: image.localPath,
                width: image.width,
                height: image.height,
                prompt: prompt,
                generationSnapshot: generationSnapshot,
              ),
            ],
            createdAt: now,
            status: 'sent',
          );
        }(),
    ];

    for (final message in appended) {
      await _ref
          .read(chatHistoryStoreProvider)
          .appendMessage(
            conversationId: sessionId,
            message: message,
            lastMessagePreview: message.displayText,
          );
    }
  }

  _ImageTarget? _resolveTarget(AppSettings settings) {
    final selectedModelRef = _config.selectedModelId?.trim();
    final selectedProviderIdFromModel =
        selectedModelRef == null || selectedModelRef.isEmpty
        ? null
        : settings.getModelProviderId(selectedModelRef);
    final selectedRawModelId =
        selectedModelRef == null || selectedModelRef.isEmpty
        ? null
        : settings.getRawModelId(selectedModelRef);

    final selectedProviderId = _config.selectedProviderId?.trim();
    if (selectedProviderId != null &&
        selectedProviderId.isNotEmpty &&
        selectedProviderIdFromModel != null &&
        selectedProviderIdFromModel.isNotEmpty &&
        selectedProviderId != selectedProviderIdFromModel) {
      return null;
    }
    ProviderAuth? provider;
    if (selectedProviderIdFromModel != null &&
        selectedProviderIdFromModel.isNotEmpty) {
      provider = settings.providers
          .where((p) => p.id == selectedProviderIdFromModel)
          .firstOrNull;
      if (provider != null && !_isProviderUsable(provider)) {
        provider = null;
      }
    }

    if (provider == null &&
        _config.selectedProviderId != null &&
        _config.selectedProviderId!.trim().isNotEmpty) {
      provider = settings.providers
          .where((p) => p.id == _config.selectedProviderId)
          .firstOrNull;
      if (provider != null && !_isProviderUsable(provider)) {
        provider = null;
      }
    }

    // 显式绑定失效必须报错，禁止换到其它渠道消耗额度。
    if (provider == null &&
        ((selectedModelRef?.isNotEmpty ?? false) ||
            (_config.selectedProviderId?.isNotEmpty ?? false))) {
      return null;
    }
    provider ??= settings.providers.firstWhere(
      (p) => _isProviderUsable(p) && _imageModelsOf(settings, p).isNotEmpty,
      orElse: () => const ProviderAuth(id: '', apiBaseUrl: '', apiKeys: []),
    );
    if (provider.id.isEmpty) return null;
    final resolvedProvider = provider;

    final allModels = _imageModelsOf(settings, resolvedProvider);
    final configuredModel = resolvedProvider.customConfig['defaultImageModel']
        ?.toString()
        .trim();
    final modelId = () {
      if (selectedRawModelId != null &&
          selectedRawModelId.isNotEmpty &&
          (selectedProviderIdFromModel == null ||
              selectedProviderIdFromModel == resolvedProvider.id)) {
        return allModels.contains(selectedRawModelId) ? selectedRawModelId : '';
      }
      if (configuredModel != null &&
          configuredModel.isNotEmpty &&
          allModels.contains(configuredModel)) {
        return configuredModel;
      }
      if (allModels.isNotEmpty) return allModels.first;
      return '';
    }();
    if (modelId.isEmpty) return null;

    final apiKey = resolvedProvider.apiKeys.isNotEmpty
        ? resolvedProvider.apiKeys.first
        : '';
    if (apiKey.trim().isEmpty &&
        _resolveRequestProvider(resolvedProvider) != 'comfyui') {
      return null;
    }
    return _ImageTarget(
      provider: resolvedProvider,
      modelId: modelId,
      apiKey: apiKey.trim(),
    );
  }

  bool _isProviderUsable(ProviderAuth provider) {
    if (!provider.enabled) return false;
    if (_resolveRequestProvider(provider) != 'comfyui' &&
        (provider.apiKeys.isEmpty || provider.apiKeys.first.trim().isEmpty)) {
      return false;
    }
    return true;
  }

  List<String> _imageModelsOf(AppSettings settings, ProviderAuth provider) {
    return settings.getProviderVisibleModelsByType(
      provider.id,
      type: ModelType.image,
    );
  }

  String _resolveRequestProvider(ProviderAuth provider) {
    return ImageProviderAdapterFactory.resolveProvider(
      provider.id,
      customConfig: provider.customConfig,
    );
  }

  Future<List<GeneratedImageFile>> _saveImages({
    required List<Uint8List> bytesList,
    required String providerId,
    required String modelId,
  }) async {
    final cancellation = RequestControl.cancellation;
    cancellation?.throwIfCancelled();
    final appDir = await appDataDirectory();
    cancellation?.throwIfCancelled();
    final outputDir = Directory(
      p.join(appDir.path, 'generated_images', providerId, modelId),
    );
    final exists = await outputDir.exists();
    cancellation?.throwIfCancelled();
    if (!exists) {
      await outputDir.create(recursive: true);
      cancellation?.throwIfCancelled();
    }

    final saveId = genId('image');
    final paths = <GeneratedImageFile>[];
    for (var i = 0; i < bytesList.length; i++) {
      final ext = _guessImageExtension(bytesList[i]);
      final filePath = p.join(outputDir.path, '${saveId}_${i + 1}.$ext');
      final file = File(filePath);
      await file.writeAsBytes(bytesList[i], flush: true);
      cancellation?.throwIfCancelled();
      final dimensions = probeImageDimensionsFromBytes(bytesList[i]);
      paths.add(
        GeneratedImageFile(
          file.path,
          width: dimensions?.width,
          height: dimensions?.height,
        ),
      );
    }
    return paths;
  }

  String _guessImageExtension(Uint8List bytes) {
    if (bytes.length > 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'png';
    }
    if (bytes.length > 3 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
      return 'jpg';
    }
    if (bytes.length > 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'webp';
    }
    return 'png';
  }

  bool _supportsSamplingParameters(AppSettings settings) {
    final target = _resolveTarget(settings);
    return target != null &&
        const [
          'novelai',
          'comfyui',
        ].contains(_resolveRequestProvider(target.provider));
  }

  bool _readInternalBool(dynamic value) {
    if (value is bool) return value;
    final text = value?.toString().trim().toLowerCase();
    return text == 'true' || text == '1' || text == 'yes';
  }

  String _nextAsyncJobId() {
    _asyncJobSeq += 1;
    return 'image_job_${DateTime.now().microsecondsSinceEpoch}_$_asyncJobSeq';
  }

  String _nextImageRequestId() {
    _imageRequestSeq += 1;
    return 'img_${DateTime.now().microsecondsSinceEpoch}_$_imageRequestSeq';
  }

  _ImagePromptBundle _buildPromptBundle({
    required String rawPrompt,
    required String requestProvider,
    String? runtimeNegativePrompt,
    String? roleArtistPresetName,
  }) {
    if (isRequestSnapshot) roleArtistPresetName = null;
    ArtistPreset? artistPreset = _config.selectedArtistPreset;
    var artistPresetSource = 'none';
    final normalizedRoleArtistPresetName = roleArtistPresetName?.trim() ?? '';
    if (normalizedRoleArtistPresetName ==
        PersonaPromptCodec.artistPresetDisabledBinding) {
      artistPreset = null;
      artistPresetSource = 'role_disabled';
    } else if (normalizedRoleArtistPresetName.isNotEmpty) {
      artistPreset = _config.artistPresets
          .where((preset) => preset.name == normalizedRoleArtistPresetName)
          .firstOrNull;
      artistPresetSource = artistPreset == null
          ? 'role_bound_missing'
          : 'role_bound';
    } else if (artistPreset != null) {
      artistPresetSource = 'global_selected';
    }

    final manga = _effectivePostProcessor(rawPrompt, requestProvider) == 'novelai_manga';
    final rawArtistPrefix = artistPreset?.content.trim() ?? '';
    final artistPromptPrefix = manga ? MangaPromptSanitizer.positive(rawArtistPrefix, rawPrompt) : rawArtistPrefix;
    final prompt = _composeArtistPrompt(
      rawPrompt,
      artistPromptPrefix,
      requestProvider: requestProvider,
    );
    final rawArtistNegative = artistPreset?.negativeContent.trim() ?? '';
    final artistNegativePrompt = manga ? MangaPromptSanitizer.negative(rawArtistNegative) : rawArtistNegative;
    var baseNegativePrompt = _mergeNegativePrompts(
      _config.defaultNegativePrompt,
      runtimeNegativePrompt,
    );
    if (manga && baseNegativePrompt != null) baseNegativePrompt = MangaPromptSanitizer.negative(baseNegativePrompt);
    final negativePrompt = _mergeNegativePrompts(
      artistNegativePrompt,
      baseNegativePrompt,
    );

    return _ImagePromptBundle(
      rawPrompt: rawPrompt,
      prompt: prompt,
      negativePrompt: negativePrompt,
      baseNegativePrompt: baseNegativePrompt,
      artistPreset: artistPreset,
      artistPresetSource: artistPresetSource,
      artistPromptPrefix: artistPromptPrefix,
      artistNegativePrompt: artistNegativePrompt,
    );
  }

  String? _mergeNegativePrompts(String? defaultText, String? runtimeText) {
    final a = defaultText?.trim() ?? '';
    final b = runtimeText?.trim() ?? '';
    if (a.isEmpty && b.isEmpty) return null;
    if (a.isEmpty) return b;
    if (b.isEmpty) return a;
    return '$a, $b';
  }

  @override
  void updateConfig(Map<String, dynamic> config) {
    _config = ImageConfig.fromJson(config);
  }

  @override
  Map<String, dynamic> getConfig() => _config.toJson();

  String _normalizeProcessedText(String text) {
    var normalized = text;
    normalized = normalized.replaceAll(RegExp(r'[ \t]{2,}'), ' ');
    normalized = normalized.replaceAll(RegExp(r'\n{3,}'), '\n\n');
    return normalized.trim();
  }
}

class _ImageTarget {
  final ProviderAuth provider;
  final String modelId;
  final String apiKey;

  const _ImageTarget({
    required this.provider,
    required this.modelId,
    required this.apiKey,
  });
}

class _ImagePromptBundle {
  final String rawPrompt;
  final String prompt;
  final String? negativePrompt;
  final String? baseNegativePrompt;
  final ArtistPreset? artistPreset;
  final String artistPresetSource;
  final String artistPromptPrefix;
  final String artistNegativePrompt;

  const _ImagePromptBundle({
    required this.rawPrompt,
    required this.prompt,
    required this.negativePrompt,
    required this.artistPreset,
    required this.baseNegativePrompt,
    required this.artistPresetSource,
    required this.artistPromptPrefix,
    required this.artistNegativePrompt,
  });
}

class GeneratedImageFile {
  const GeneratedImageFile(this.localPath, {this.width, this.height});
  final String localPath;
  final int? width, height;
}

class InlineImageGenerationResult {
  final bool success;
  final String? localPath;
  final List<String> localPaths;
  final List<GeneratedImageFile> images;
  final int? _width, _height;
  int? get width =>
      success ? (images.isEmpty ? null : images.first.width) : _width;
  int? get height =>
      success ? (images.isEmpty ? null : images.first.height) : _height;
  final String? rawPrompt;
  final String? prompt;
  final String? negativePrompt;
  final String? artistPresetName;
  final String? artistPresetSource;
  final String? error;
  final ImageGenerationSnapshot? generationSnapshot;

  const InlineImageGenerationResult.success({
    required this.localPath,
    this.localPaths = const [],
    this.images = const [],
    required this.rawPrompt,
    required this.prompt,
    required this.negativePrompt,
    required this.artistPresetName,
    required this.artistPresetSource,
    this.generationSnapshot,
  }) : success = true,
       _width = null,
       _height = null,
       error = null;

  const InlineImageGenerationResult.failure(
    this.error, {
    this.rawPrompt,
    this.prompt,
    this.negativePrompt,
    this.generationSnapshot,
    int? width,
    int? height,
  }) : success = false,
       localPath = null,
       localPaths = const [],
       images = const [],
       // Preserve public named parameters while storing failure-only dimensions.
       // ignore: prefer_initializing_formals
       _width = width,
       // ignore: prefer_initializing_formals
       _height = height,
       artistPresetName = null,
       artistPresetSource = null;
}

class _SavedImages {
  const _SavedImages(this.images, this.snapshot);
  final List<GeneratedImageFile> images;
  List<String> get paths => [for (final image in images) image.localPath];
  final ImageGenerationSnapshot? snapshot;
}
