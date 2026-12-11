import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:aicove_flutter/src/core/api/providers/google_api_mode.dart';
import 'package:aicove_flutter/src/features/settings/app_settings.dart';
import 'package:aicove_flutter/src/features/settings/data/local/ui_models_store_local_data_source.dart';
import 'package:aicove_flutter/src/features/settings/data/support/ui_models_store_support.dart';
import 'package:aicove_flutter/src/ui/theme/moe_glass_theme.dart';
import 'package:aicove_flutter/src/features/settings/provider_detail/provider_detail_actions.dart';
import 'package:aicove_flutter/src/features/settings/provider_detail/provider_detail_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('colon model IDs keep their provider and persisted type', () async {
    const models = ['gemini:2.5-flash-image', 'openai:gpt-image-1',
      'openai__2:own-model'];
    SharedPreferences.setMockInitialValues({
      kUiModelsStoreKey: jsonEncode({
        'providers': [
          for (final id in ['gemini', 'openai', 'openai__2'])
            {
              'id': id,
              'enabled': true,
              'models': id == 'openai__2' ? models : <String>[],
              'visible_models': id == 'openai__2' ? models : <String>[],
              'capabilities': ['chat'],
            },
        ],
      }),
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final settings = await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);
    for (final model in models) {
      final ref = 'openai__2:$model';
      expect(settings.buildModelRef('openai__2', model), ref);
      expect(settings.getRawModelId(model), model);
      expect(settings.getRawModelId(ref), model);
      expect(settings.getModelProviderId(ref), 'openai__2');
      expect(settings.getModelProviderId(model), 'openai__2');
      expect(settings.buildModelRef('openai__2', ref), ref);
      await notifier.setModelType(modelId: ref, type: ModelType.image);
      final stored = await notifier.readStored();
      expect(stored.modelTypes[ref], 'image');
      expect(stored.getModelType(ref), ModelType.image);
    }
    final reloaded = ProviderContainer();
    addTearDown(reloaded.dispose);
    final restored = await reloaded.read(appSettingsProvider.future);
    for (final model in models) {
      expect(restored.getModelType('openai__2:$model'), ModelType.image);
    }
  });

  test('image format switching removes channel default for generic format', () async {
    SharedPreferences.setMockInitialValues({
      kUiModelsStoreKey: jsonEncode({
        'providers': [
          {
            'id': 'paint',
            'enabled': true,
            'models': ['custom-paint'],
            'visible_models': ['custom-paint'],
            'capabilities': ['image'],
            'custom_config': {
              'requestFormat': 'comfyui',
              'defaultModelType': 'image',
              'apiPath': '/chat/completions',
            },
          },
        ],
      }),
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final settings = await container.read(appSettingsProvider.future);
    await container.read(providerDetailActionsProvider).updateRequestFormat(
      settings.getProvider('paint')!,
      ProviderDetailRequestFormat.openai,
      '/chat/completions',
    );
    final saved = await container.read(appSettingsProvider.notifier).readStored();
    final provider = saved.getProvider('paint')!;
    expect(provider.customConfig.containsKey('apiPath'), isFalse);
    expect(provider.customConfig['requestFormat'], 'openai');
    expect(provider.customConfig['defaultModelType'], isNull);
    expect(saved.getModelType('paint:custom-paint'), ModelType.chat);
  });

  test('mixed channel retains chat path while dedicated image formats remove it', () async {
    SharedPreferences.setMockInitialValues({
      kUiModelsStoreKey: jsonEncode({
        'providers': [{
          'id': 'mixed',
          'enabled': true,
          'models': ['gpt-4o', 'custom-paint'],
          'visible_models': ['gpt-4o', 'custom-paint'],
          'custom_config': {'requestFormat': 'openai'},
        }],
        'model_types': {'mixed:custom-paint': 'image'},
      }),
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);
    final actions = container.read(providerDetailActionsProvider);
    var provider = (await notifier.readStored()).getProvider('mixed')!;
    await actions.updateRequestFormat(provider, ProviderDetailRequestFormat.openai,
        '/chat/completions');
    provider = (await notifier.readStored()).getProvider('mixed')!;
    expect(provider.customConfig['apiPath'], '/chat/completions');
    for (final format in [ProviderDetailRequestFormat.comfyui,
        ProviderDetailRequestFormat.novelai]) {
      await actions.updateRequestFormat(provider, format, '/chat/completions');
      provider = (await notifier.readStored()).getProvider('mixed')!;
      expect(provider.customConfig.containsKey('apiPath'), isFalse);
    }
  });

  test('setting chat preserves another provider legacy bare override', () async {
    SharedPreferences.setMockInitialValues({
      kUiModelsStoreKey: jsonEncode({
        'providers': [
          for (final id in ['first', 'second'])
            {
              'id': id,
              'enabled': true,
              'models': ['shared-model'],
              'visible_models': ['shared-model'],
              'capabilities': ['chat'],
              'custom_config': {'requestFormat': 'openai', 'apiPath': '/chat/completions'},
            },
        ],
        'model_types': {'shared-model': 'image'},
      }),
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);
    await notifier.setModelType(modelId: 'first:shared-model', type: ModelType.chat);
    final saved = await notifier.readStored();
    expect(saved.getModelType('first:shared-model'), ModelType.chat);
    expect(saved.modelTypes['first:shared-model'], 'chat');
    expect(saved.modelTypes['shared-model'], 'image');
    expect(saved.getModelType('second:shared-model'), ModelType.image);
    await notifier.setModelType(modelId: 'shared-model', type: ModelType.chat);
    final cleared = await notifier.readStored();
    expect(cleared.modelTypes.containsKey('shared-model'), isFalse);
    expect(cleared.getModelType('first:shared-model'), ModelType.chat);
  });

  test('media normalization and import respect bare overrides behind empty scoped keys', () async {
    for (final capability in ['tts', 'stt', 'image']) {
      final raw = <String, dynamic>{
        'providers': [{
          'id': 'media',
          'models': ['custom-model'],
          'visible_models': ['custom-model'],
          'capabilities': [capability],
          'custom_config': {'requestFormat': capability == 'tts' ? 'openai_tts' : 'openai'},
        }],
        'model_types': {'media:custom-model': '  ', 'custom-model': 'chat'},
      };
      final normalized = mapUiModelsToAppSettings(normalizeUiModelsStoreData(raw));
      expect(normalized.getModelType('media:custom-model'), ModelType.chat);
      SharedPreferences.setMockInitialValues({kUiModelsStoreKey: jsonEncode(raw)});
      final imported = await const UiModelsStoreLocalDataSource().importProvider(
        providerId: 'media',
        apiKey: '',
        apiBaseUrl: 'https://example.invalid/v1',
        capabilities: [capability],
        models: ['custom-model'],
      );
      expect(mapUiModelsToAppSettings(imported).getModelType('media:custom-model'), ModelType.chat);
    }
    final mixed = normalizeUiModelsStoreData({
      'providers': [{
        'id': 'voice',
        'models': ['custom-model'],
        'visible_models': ['custom-model'],
        'capabilities': ['chat', 'tts'],
        'custom_config': {'requestFormat': 'openai_tts'},
      }],
      'model_types': {'voice:custom-model': '', 'custom-model': 'tts'},
    });
    expect(mapUiModelsToAppSettings(mixed).getModelType('voice:custom-model'), ModelType.tts);
  });

  group('per-model purpose selection', () {
    Future<ProviderContainer> loadChatProvider({
      List<String> models = const ['gpt-4o'],
      Map<String, String> modelTypes = const {},
    }) async {
      SharedPreferences.setMockInitialValues({
        kUiModelsStoreKey: jsonEncode({
          'providers': [{
            'id': 'openai',
            'enabled': true,
            'models': models,
            'visible_models': models,
            'capabilities': ['chat'],
            'custom_config': {'requestFormat': 'openai'},
          }],
          'model_types': modelTypes,
        }),
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await container.read(appSettingsProvider.future);
      return container;
    }

    void expectMixed(AppSettings settings) {
      final provider = settings.getProvider('openai')!;
      expect(provider.capabilities, unorderedEquals(['chat', 'image']));
      expect(provider.customConfig['defaultModelType'], isNull);
      expect(settings.getModelType('openai:gpt-4o'), ModelType.chat);
      expect(settings.getModelType('openai:my-custom-paint'), ModelType.image);
      expect(settings.getProviderVisibleModelsByType('openai', type: ModelType.chat), ['gpt-4o']);
      expect(settings.getProviderVisibleModelsByType('openai', type: ModelType.image), ['my-custom-paint']);
      expect(settings.modelList, contains('openai:gpt-4o'));
      expect(settings.modelList, isNot(contains('openai:my-custom-paint')));
      expect(ProviderDetailRequestFormat.forProvider(provider, settings: settings),
          ProviderDetailRequestFormat.chatFormats);
    }

    test('selected image purpose keeps mixed chat and image capabilities', () async {
      final container = await loadChatProvider();
      final notifier = container.read(appSettingsProvider.notifier);
      await notifier.updateProviderModels(
        providerId: 'openai',
        allModels: const ['gpt-4o', 'my-custom-paint'],
        visibleModels: const ['gpt-4o', 'my-custom-paint'],
        selectedModelTypes: const {'my-custom-paint': ModelType.image},
      );
      expectMixed(container.read(appSettingsProvider).requireValue);
      expectMixed(await notifier.readStored());
      await notifier.updateProviderModels(
        providerId: 'openai',
        allModels: const ['gpt-4o', 'my-custom-paint'],
        visibleModels: const ['my-custom-paint'],
        hiddenModels: const ['gpt-4o'],
      );
      final hidden = await notifier.readStored();
      final provider = hidden.getProvider('openai')!;
      expect(provider.capabilities, ['image']);
      expect(hidden.getProviderVisibleModelsByType('openai', type: ModelType.chat), isEmpty);
      expect(hidden.getProviderVisibleModelsByType('openai', type: ModelType.image), ['my-custom-paint']);
      expect(hidden.modelList.where((id) => id.startsWith('openai:')), isEmpty);
      expect(ProviderDetailRequestFormat.forProvider(provider, settings: hidden),
          ProviderDetailRequestFormat.imageFormats);
    });

    test('addCustomModel atomically publishes image type without changing chat', () async {
      final container = await loadChatProvider();
      final subscription = container.listen(appSettingsProvider, (previous, next) {
        final settings = next.value;
        if (settings?.getProvider('openai')?.visibleModels.contains('my-custom-paint') ?? false) {
          expectMixed(settings!);
        }
      });
      addTearDown(subscription.close);
      final notifier = container.read(appSettingsProvider.notifier);
      await notifier.addCustomModel(
        providerId: 'openai',
        modelId: 'my-custom-paint',
        modelType: ModelType.image,
      );
      expectMixed(await notifier.readStored());
    });

    test('OpenAI with only STT can later add a chat model', () async {
      final container = await loadChatProvider(models: const ['whisper-1']);
      final notifier = container.read(appSettingsProvider.notifier);
      expect(container.read(appSettingsProvider).requireValue.getProvider('openai')!.capabilities, ['stt']);
      await notifier.addCustomModel(providerId: 'openai', modelId: 'gpt-4o');
      final saved = await notifier.readStored();
      expect(saved.getProvider('openai')!.customConfig['defaultModelType'], isNull);
      expect(saved.getModelType('openai:whisper-1'), ModelType.stt);
      expect(saved.getModelType('openai:gpt-4o'), ModelType.chat);
      expect(saved.getProvider('openai')!.capabilities, unorderedEquals(['stt', 'chat']));
      expect(saved.modelList, contains('openai:gpt-4o'));
    });

    test('bare ID chat restores a name-inferred image model after reload', () async {
      final container = await loadChatProvider(
        models: const ['gpt-image-1'],
        modelTypes: const {'gpt-image-1': 'chat'},
      );
      final notifier = container.read(appSettingsProvider.notifier);
      await notifier.setModelType(modelId: 'gpt-image-1', type: ModelType.chat);
      final saved = await notifier.readStored();
      expect(saved.getModelType('openai:gpt-image-1'), ModelType.chat);
      expect(saved.modelList, contains('openai:gpt-image-1'));
      final reloaded = ProviderContainer();
      addTearDown(reloaded.dispose);
      final restored = await reloaded.read(appSettingsProvider.future);
      expect(restored.getModelType('openai:gpt-image-1'), ModelType.chat);
    });

    test('importCustomModel persists explicit type overrides before classification', () async {
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await container.read(appSettingsProvider.future);
      final notifier = container.read(appSettingsProvider.notifier);
      await notifier.importCustomModel(
        name: null,
        apiKey: 'k',
        apiBaseUrl: 'https://example.invalid/v1',
        provider: 'openai',
        allModels: const ['gpt-4o', 'my-custom-paint'],
        visibleModels: const ['gpt-4o', 'my-custom-paint'],
        customConfig: const {'requestFormat': 'openai'},
        modelTypeOverrides: const {'my-custom-paint': 'image'},
      );
      expectMixed(await notifier.readStored());
    });
  });

  group('visible default chat models', () {
    Map<String, dynamic> provider(String id, List<String> models,
        List<String> visible, {bool enabled = true, String? displayName}) => {
          'id': id,
          'displayName': displayName,
          'enabled': enabled,
          'models': models,
          'visible_models': visible,
          'hidden_models': models.where((model) => !visible.contains(model)).toList(),
          'capabilities': <String>['chat'],
        };

    Future<dynamic> load(List<Map<String, dynamic>> providers,
        List<String> defaults, {List<String> legacyVisible = const []}) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'aicove.ui_models.v1': jsonEncode({
          'providers': providers,
          'default_chat_models': defaults,
          'visible_models': legacyVisible,
        }),
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      return container.read(appSettingsProvider.future);
    }

    test('hidden models stay out of visible models and default queue', () async {
      final partial = await load([
        provider('a', ['gpt-4o', 'other'], ['other']),
      ], ['a:gpt-4o', 'a:other']);
      expect(partial.modelList, ['a:other']);
      expect(partial.defaultChatModels, ['a:other']);
      expect(partial.allKnownModels, ['a:gpt-4o', 'a:other']);

      final hidden = await load([
        provider('a', ['gpt-4o', 'other'], []),
      ], ['a:gpt-4o', 'a:other'], legacyVisible: ['gpt-4o']);
      expect(hidden.modelList, isEmpty);
      expect(hidden.defaultChatModels, isEmpty);
      expect(hidden.allKnownModels, ['a:gpt-4o', 'a:other']);
      expect(hidden.defaultModelName, isNot(anyOf('a:gpt-4o', 'a:other')));
    });

    test('provider display name falls back to normalized provider ID', () async {
      final settings = await load([
        provider('a', ['other'], ['other'], displayName: '  Named  '),
        provider('b', ['other'], ['other'], displayName: '  '),
        provider('c', ['other'], ['other']),
      ], ['a:other']);
      expect(settings.getProviderDisplayName(' a '), 'Named');
      expect(settings.getProviderDisplayName(' b '), 'b');
      expect(settings.getProviderDisplayName('c'), 'c');
      expect(settings.getProviderDisplayName(' unknown '), 'unknown');
      expect(settings.getProviderDisplayName('  '), '');
    });

    test('disabled provider model is not remapped to another provider', () async {
      final settings = await load([
        provider('a', ['gpt-4o'], ['gpt-4o'], enabled: false),
        provider('b', ['gpt-4o'], ['gpt-4o']),
        provider('c', ['other'], ['other']),
      ], ['a:gpt-4o', 'c:other']);
      expect(settings.defaultChatModels, ['c:other']);
      expect(settings.modelList, ['b:gpt-4o', 'c:other']);
    });
  });

  test('message format strategy changed should persist as pure UI config',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    final toggled = settings.messageFormatConfig.copyWith(
      enableChunking: !settings.messageFormatConfig.enableChunking,
    );
    await notifier.updateMessageFormatConfig(toggled);

    expect(
      container
          .read(appSettingsProvider)
          .requireValue
          .messageFormatConfig
          .toJson(),
      toggled.toJson(),
    );

    await notifier.updateMessageFormatConfig(toggled);
    expect(
      container
          .read(appSettingsProvider)
          .requireValue
          .messageFormatConfig
          .toJson(),
      toggled.toJson(),
    );
  });

  test('failed import keeps appSettingsProvider in data state', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final initial = await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    await expectLater(
      notifier.importCustomModel(
        name: null,
        apiKey: 'invalid-key',
        apiBaseUrl: 'http://[::1',
        provider: 'openai',
        customConfig: const <String, dynamic>{'requestFormat': 'openai'},
      ),
      throwsA(isA<Exception>()),
    );

    final state = container.read(appSettingsProvider);
    expect(state.hasError, isFalse);
    expect(state.isLoading, isFalse);

    final after = state.requireValue;
    expect(after.providers.length, initial.providers.length);
    expect(after.defaultModelName, initial.defaultModelName);
  });

  test('fresh defaults keep only the slim built-in provider list', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);

    expect(settings.providers.map((p) => p.id), <String>[
      'deepseek',
      'openrouter',
      'aliyun',
      'fish_audio',
      'novelai',
      'gemini',
    ]);
  });

  group('built-in Fish Audio free-only migration', () {
    Map<String, dynamic> fishStore(List<String> appliedMigrations) =>
        <String, dynamic>{
          'providers': [
            {
              'id': 'fish_audio',
              'displayName': 'Fish Audio',
              'apiKeys': <String>[],
              'apiBaseUrl': 'https://api.fish.audio/v1',
              'enabled': false,
              'models': <String>['s2.1-pro-free', 's2.1-pro'],
              'visible_models': <String>['s2.1-pro-free', 's2.1-pro'],
              'hidden_models': <String>[],
              'capabilities': <String>['tts'],
              'custom_config': <String, dynamic>{'requestFormat': 'fish_audio'},
            },
          ],
          'applied_migrations': appliedMigrations,
        };

    Future<ProviderAuth> loadFish(Map<String, dynamic> store) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'aicove.ui_models.v1': jsonEncode(store),
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final settings = await container.read(appSettingsProvider.future);
      return settings.providers.firstWhere((p) => p.id == 'fish_audio');
    }

    test('removes s2.1-pro from an existing built-in Fish provider', () async {
      final provider = await loadFish(
        fishStore(<String>[kFishAudioProviderBackfillMigrationId]),
      );
      expect(provider.models, unorderedEquals(<String>['s3-pro-free', 's2.1-pro-free']));
      expect(provider.visibleModels, <String>['s3-pro-free']);

      final prefs = await SharedPreferences.getInstance();
      final saved = jsonDecode(prefs.getString('aicove.ui_models.v1')!) as Map;
      expect(saved['applied_migrations'],
          contains(kFishAudioFreeOnlyMigrationId));
    });

    test('keeps s2.1-pro the user re-added after the migration ran', () async {
      final provider = await loadFish(fishStore(<String>[
        kFishAudioProviderBackfillMigrationId,
        kFishAudioFreeOnlyMigrationId,
      ]));
      expect(
        provider.models,
        unorderedEquals(<String>['s3-pro-free', 's2.1-pro-free', 's2.1-pro']),
      );
    });

    test('swaps the visible free model to S3 and keeps the old id', () async {
      final store = fishStore(<String>[
        kFishAudioProviderBackfillMigrationId,
        kFishAudioFreeOnlyMigrationId,
      ]);
      final fish = (store['providers'] as List).single as Map;
      fish['models'] = <String>['s2-pro', 's2.1-pro-free'];
      fish['visible_models'] = <String>['s2-pro', 's2.1-pro-free'];
      final provider = await loadFish(store);
      expect(provider.models, unorderedEquals(<String>['s3-pro-free', 's2-pro', 's2.1-pro-free']));
      expect(provider.visibleModels, <String>['s2-pro', 's3-pro-free']);
    });

    test('does not re-add S3 after the user removed it', () async {
      final provider = await loadFish(fishStore(<String>[
        kFishAudioProviderBackfillMigrationId,
        kFishAudioFreeOnlyMigrationId,
        kFishAudioS3FreeMigrationId,
      ]));
      expect(provider.models, isNot(contains('s3-pro-free')));
    });
  });

  test('fresh defaults should include built-in Gemini provider', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    final provider = settings.providers.firstWhere((p) => p.id == 'gemini');

    expect(provider.displayName, kGoogleGeminiProviderDisplayName);
    expect(provider.apiBaseUrl, kGeminiDeveloperApiBase);
    expect(provider.enabled, isFalse);
    expect(provider.visibleModels, isEmpty);
    expect(provider.models, isEmpty);
    expect(provider.customConfig['requestFormat'], 'gemini');
    expect(
        provider.customConfig.containsKey(kGoogleVertexExpressField), isFalse);
  });

  test('legacy store no longer backfills removed built-in providers',
      () async {
    final legacyStore = <String, dynamic>{
      'providers': [
        {
          'id': 'openai',
          'displayName': 'OpenAI',
          'apiKeys': <String>[],
          'apiBaseUrl': 'https://api.example.com/v1',
          'enabled': true,
          'models': <String>['gpt-4o'],
          'visible_models': <String>['gpt-4o'],
          'hidden_models': <String>[],
          'capabilities': <String>['chat'],
        },
      ],
      'default_model': 'openai:gpt-4o',
      'default_chat_models': <String>['openai:gpt-4o'],
      'visible_models': <String>['gpt-4o'],
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(legacyStore),
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    expect(settings.providers.map((p) => p.id), isNot(contains('zai')));
  });

  test('import with explicit empty model list still saves provider', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    await notifier.importCustomModel(
      name: null,
      apiKey: 'dummy-key',
      apiBaseUrl: 'https://example.invalid/v1',
      provider: 'openai',
      customConfig: const <String, dynamic>{'requestFormat': 'openai'},
      allModels: const <String>[],
      visibleModels: const <String>[],
    );

    final settings = container.read(appSettingsProvider).requireValue;
    final provider = settings.providers.firstWhere((p) => p.id == 'openai');
    expect(provider.models, isEmpty);
    expect(provider.visibleModels, isEmpty);
  });

  test('mixed provider import should preserve embedding models and derive tags',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    await notifier.importCustomModel(
      name: null,
      apiKey: 'dummy-key',
      apiBaseUrl: 'https://example.invalid/v1beta',
      provider: 'gemini',
      customConfig: const <String, dynamic>{'requestFormat': 'gemini'},
      allModels: const <String>['gemini-2.0-flash', 'text-embedding-004'],
      visibleModels: const <String>['gemini-2.0-flash', 'text-embedding-004'],
    );

    final settings = container.read(appSettingsProvider).requireValue;
    final provider = settings.providers.firstWhere(
      (p) => p.apiBaseUrl == 'https://example.invalid/v1beta',
    );
    expect(provider.models, contains('gemini-2.0-flash'));
    expect(provider.models, contains('text-embedding-004'));
    expect(provider.visibleModels, contains('text-embedding-004'));
    expect(provider.capabilities, containsAll(<String>['chat', 'embedding']));
  });

  test('mixed provider update should keep explicit model_types models',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'gemini',
          'displayName': 'Gemini',
          'apiKeys': <String>['dummy-key'],
          'apiBaseUrl': 'https://generativelanguage.googleapis.com/v1beta',
          'enabled': true,
          'models': <String>['gemini-2.0-flash'],
          'visible_models': <String>['gemini-2.0-flash'],
          'hidden_models': <String>[],
          'capabilities': <String>['chat'],
        },
      ],
      'model_types': <String, String>{
        'gemini:custom-model': 'embedding',
      },
      'default_model': 'gemini:gemini-2.0-flash',
      'default_chat_models': <String>['gemini:gemini-2.0-flash'],
      'visible_models': <String>['gemini-2.0-flash'],
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    await notifier.updateProviderModels(
      providerId: 'gemini',
      allModels: const <String>['custom-model', 'gemini-2.0-flash'],
      visibleModels: const <String>['custom-model', 'gemini-2.0-flash'],
    );

    final settings = container.read(appSettingsProvider).requireValue;
    final provider = settings.providers.firstWhere((p) => p.id == 'gemini');
    expect(provider.models, <String>['custom-model', 'gemini-2.0-flash']);
    expect(
        provider.visibleModels, <String>['custom-model', 'gemini-2.0-flash']);
    expect(provider.capabilities, containsAll(<String>['chat', 'embedding']));
  });

  test(
      'addCustomModel should append model into provider models and visible list',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'openai',
          'displayName': 'OpenAI',
          'apiKeys': <String>['dummy-key'],
          'apiBaseUrl': 'https://api.example.com/v1',
          'enabled': true,
          'models': <String>['gpt-4o-mini'],
          'visible_models': <String>['gpt-4o-mini'],
          'hidden_models': <String>[],
          'capabilities': <String>['chat'],
        },
      ],
      'default_model': 'openai:gpt-4o-mini',
      'default_chat_models': <String>['openai:gpt-4o-mini'],
      'visible_models': <String>['gpt-4o-mini'],
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    await notifier.addCustomModel(
      providerId: 'openai',
      modelId: 'gpt-5-custom',
      displayName: 'GPT-5 Custom',
    );

    final settings = container.read(appSettingsProvider).requireValue;
    final provider = settings.providers.firstWhere((p) => p.id == 'openai');
    expect(provider.models, contains('gpt-5-custom'));
    expect(provider.visibleModels, contains('gpt-5-custom'));
    expect(
      settings.getModelDisplayName('openai:gpt-5-custom'),
      'GPT-5 Custom',
    );
  });

  test('legacy Gemini vertexExpress provider should preserve custom baseUrl',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'gemini',
          'displayName': 'Gemini',
          'apiKeys': <String>['vertex-key'],
          'apiBaseUrl':
              'https://aiplatform.googleapis.com/v1/publishers/google',
          'enabled': true,
          'models': <String>['gemini-2.5-pro'],
          'visible_models': <String>['gemini-2.5-pro'],
          'hidden_models': <String>[],
          'capabilities': <String>['chat'],
          'custom_config': <String, dynamic>{
            'requestFormat': 'gemini',
            'vertexExpress': true,
          },
        },
      ],
      'default_model': 'gemini:gemini-2.5-pro',
      'default_chat_models': <String>['gemini:gemini-2.5-pro'],
      'default_vision_model': 'gemini:gemini-2.5-pro',
      'model_display_names': <String, String>{
        'gemini:gemini-2.5-pro': 'Gemini 2.5 Pro',
      },
      'model_types': <String, String>{
        'gemini:gemini-2.5-pro': 'chat',
      },
      'auto_reply_settings': <String, dynamic>{
        'enabled': false,
        'analyzer_provider': 'gemini',
        'analyzer_model': 'gemini:gemini-2.5-pro',
      },
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    final provider = settings.providers.firstWhere((p) => p.id == 'gemini');

    expect(provider.id, 'gemini');
    expect(provider.displayName, 'Gemini');
    expect(
      provider.apiBaseUrl,
      'https://aiplatform.googleapis.com/v1/publishers/google',
    );
    expect(provider.customConfig['requestFormat'], 'gemini');
    expect(provider.customConfig['vertexExpress'], isTrue);
    expect(settings.defaultModelName, 'gemini:gemini-2.5-pro');
    expect(settings.defaultChatModels, <String>['gemini:gemini-2.5-pro']);

    final prefs = await SharedPreferences.getInstance();
    final saved = jsonDecode(prefs.getString('aicove.ui_models.v1')!)
        as Map<String, dynamic>;
    final savedProviders =
        (saved['providers'] as List).cast<Map<String, dynamic>>();
    final savedProvider = savedProviders.firstWhere(
      (provider) => provider['id'] == 'gemini',
    );
    expect(savedProvider['id'], 'gemini');
    expect(
      savedProvider['apiBaseUrl'],
      'https://aiplatform.googleapis.com/v1/publishers/google',
    );
    expect(
      ((savedProvider['custom_config']
          as Map<String, dynamic>)['vertexExpress']),
      isTrue,
    );
    expect(saved['default_model'], 'gemini:gemini-2.5-pro');
    expect(
      (saved['auto_reply_settings']
          as Map<String, dynamic>)['analyzer_provider'],
      'gemini',
    );
    expect(
      (saved['auto_reply_settings'] as Map<String, dynamic>)['analyzer_model'],
      'gemini:gemini-2.5-pro',
    );
  });

  test('importing openai provider twice should not overwrite old provider',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    await notifier.importCustomModel(
      name: null,
      apiKey: 'key-1',
      apiBaseUrl: 'https://api.first.example/v1',
      provider: 'openai',
      displayName: '渠道A',
      customConfig: const <String, dynamic>{'requestFormat': 'openai'},
      allModels: const <String>['gpt-4o-mini'],
      visibleModels: const <String>['gpt-4o-mini'],
    );

    await notifier.importCustomModel(
      name: null,
      apiKey: 'key-2',
      apiBaseUrl: 'https://api.second.example/v1',
      provider: 'openai',
      displayName: '渠道B',
      customConfig: const <String, dynamic>{'requestFormat': 'openai'},
      allModels: const <String>['gpt-4o-mini'],
      visibleModels: const <String>['gpt-4o-mini'],
    );

    final settings = container.read(appSettingsProvider).requireValue;
    final first = settings.providers.firstWhere((p) => p.id == 'openai');
    final second = settings.providers.firstWhere((p) => p.id == 'openai__2');

    expect(first.apiBaseUrl, 'https://api.first.example/v1');
    expect(second.apiBaseUrl, 'https://api.second.example/v1');
    expect(second.visibleModels, contains('gpt-4o-mini'));
  });

  test('importing novelai provider twice should not overwrite old provider',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    await notifier.importCustomModel(
      name: null,
      apiKey: 'nai-key-1',
      apiBaseUrl: 'https://image.first.example',
      provider: 'novelai',
      displayName: 'NovelAI A',
      customConfig: const <String, dynamic>{'requestFormat': 'novelai'},
      allModels: const <String>['nai-diffusion-4-5-curated'],
      visibleModels: const <String>['nai-diffusion-4-5-curated'],
    );

    await notifier.importCustomModel(
      name: null,
      apiKey: 'nai-key-2',
      apiBaseUrl: 'https://image.second.example',
      provider: 'novelai',
      displayName: 'NovelAI B',
      customConfig: const <String, dynamic>{'requestFormat': 'novelai'},
      allModels: const <String>['nai-diffusion-4-5-curated'],
      visibleModels: const <String>['nai-diffusion-4-5-curated'],
    );

    final settings = container.read(appSettingsProvider).requireValue;
    final providerIds = settings.providers.map((p) => p.id).toList();
    final second = settings.providers.firstWhere((p) => p.id == 'novelai__2');

    expect(providerIds, contains('novelai'));
    expect(providerIds, contains('novelai__2'));
    expect(second.visibleModels, contains('nai-diffusion-4-5-curated'));
  });

  test('model chat capabilities can be set and cleared per model', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    await notifier.importCustomModel(
      name: null,
      apiKey: 'key-cap',
      apiBaseUrl: 'https://api.cap.example/v1',
      provider: 'openai',
      customConfig: const <String, dynamic>{'requestFormat': 'openai'},
      allModels: const <String>['gpt-4o'],
      visibleModels: const <String>['gpt-4o'],
    );

    const modelRef = 'openai:gpt-4o';
    await notifier.updateModelConfig(
      modelId: modelRef,
      chatCapabilities: const <String>['tools'],
    );

    var settings = container.read(appSettingsProvider).requireValue;
    expect(settings.getModelConfig(modelRef).chatCapabilities, ['tools']);
    expect(
      settings.hasChatModelCapability(modelRef, ChatModelCapability.tools),
      isTrue,
    );
    expect(
      settings.hasChatModelCapability(modelRef, ChatModelCapability.vision),
      isFalse,
    );

    await notifier.updateModelConfig(
      modelId: modelRef,
      clearChatCapabilities: true,
    );

    settings = container.read(appSettingsProvider).requireValue;
    expect(settings.getModelConfig(modelRef).chatCapabilities, isNull);
    expect(
      settings.hasChatModelCapability(modelRef, ChatModelCapability.vision),
      isTrue,
    );
  });

  test('setModelType stores explicit chat override when inference is non-chat',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'voice',
          'displayName': '语音渠道',
          'apiKeys': <String>['dummy-key'],
          'apiBaseUrl': 'https://voice.example/v1',
          'enabled': true,
          'models': <String>['speech-2.8-hd'],
          'visible_models': <String>['speech-2.8-hd'],
          'hidden_models': <String>[],
          'capabilities': <String>['tts'],
        },
      ],
      'default_model': 'voice:speech-2.8-hd',
      'visible_models': <String>['speech-2.8-hd'],
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    var settings = await container.read(appSettingsProvider.future);
    const modelRef = 'voice:speech-2.8-hd';
    expect(settings.getModelType(modelRef), ModelType.tts);

    final notifier = container.read(appSettingsProvider.notifier);
    await notifier.setModelType(modelId: modelRef, type: ModelType.chat);

    settings = container.read(appSettingsProvider).requireValue;
    expect(settings.getModelType(modelRef), ModelType.chat);
    expect(settings.modelTypes[modelRef], 'chat');

    final prefs = await SharedPreferences.getInstance();
    final saved = jsonDecode(prefs.getString('aicove.ui_models.v1')!)
        as Map<String, dynamic>;
    expect(
      (saved['model_types'] as Map<String, dynamic>)[modelRef],
      'chat',
    );
  });

  test('disabled providers are excluded from model list and defaults',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'enabled',
          'displayName': '启用渠道',
          'apiKeys': <String>[],
          'apiBaseUrl': 'https://enabled.example/v1',
          'enabled': true,
          'models': <String>['model-on'],
          'visible_models': <String>['model-on'],
          'hidden_models': <String>[],
          'capabilities': <String>['chat'],
        },
        {
          'id': 'disabled',
          'displayName': '禁用渠道',
          'apiKeys': <String>[],
          'apiBaseUrl': 'https://disabled.example/v1',
          'enabled': false,
          'models': <String>['model-off'],
          'visible_models': <String>['model-off'],
          'hidden_models': <String>[],
          'capabilities': <String>['chat'],
        },
      ],
      'default_model': 'disabled:model-off',
      'default_chat_models': <String>[
        'enabled:model-on',
        'disabled:model-off',
      ],
      'visible_models': <String>['model-on', 'model-off'],
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    expect(settings.modelList, ['enabled:model-on']);
    expect(settings.defaultModelName, 'enabled:model-on');
    expect(settings.defaultChatModels, ['enabled:model-on']);
  });

  test('setDefaultModelName should also update defaultChatModels priority',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'enabled',
          'displayName': '启用渠道',
          'apiKeys': <String>[],
          'apiBaseUrl': 'https://enabled.example/v1',
          'enabled': true,
          'models': <String>['model-a', 'model-b'],
          'visible_models': <String>['model-a', 'model-b'],
          'hidden_models': <String>[],
          'capabilities': <String>['chat'],
        },
      ],
      'default_model': 'enabled:model-a',
      'default_chat_models': <String>['enabled:model-a', 'enabled:model-b'],
      'visible_models': <String>['model-a', 'model-b'],
    };
    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);
    await notifier.setDefaultModelName('enabled:model-b');

    final settings = container.read(appSettingsProvider).requireValue;
    expect(settings.defaultModelName, 'enabled:model-b');
    expect(
      settings.defaultChatModels,
      <String>['enabled:model-b', 'enabled:model-a'],
    );
  });

  test('obsolete message count is ignored; context defaults to 272k', () async {
    SharedPreferences.setMockInitialValues({'aicove.ui_models.v1': jsonEncode({'history_message_limit': 3})});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect((await container.read(appSettingsProvider.future)).contextWindowTokens, 272000);
    await container.read(appSettingsProvider.notifier).setContextWindowTokens(300000);
    final prefs = await SharedPreferences.getInstance();
    final saved = jsonDecode(prefs.getString('aicove.ui_models.v1')!) as Map<String, dynamic>;
    expect(saved.containsKey('history_message_limit'), isFalse);
  });

  test('context_window_tokens should load from persisted store', () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'openai',
          'displayName': 'OpenAI',
          'apiKeys': <String>[],
          'apiBaseUrl': 'https://api.example.com/v1',
          'enabled': true,
          'models': <String>['gpt-4o'],
          'visible_models': <String>['gpt-4o'],
          'hidden_models': <String>[],
          'capabilities': <String>['chat'],
        },
      ],
      'default_model': 'openai:gpt-4o',
      'default_chat_models': <String>['openai:gpt-4o'],
      'visible_models': <String>['gpt-4o'],
      'context_window_tokens': 42,
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    expect(settings.contextWindowTokens, 42);
  });

  test('setContextWindowTokens should persist values', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    await notifier.setContextWindowTokens(36);

    final settings = container.read(appSettingsProvider).requireValue;
    expect(settings.contextWindowTokens, 36);

    final prefs = await SharedPreferences.getInstance();
    final saved = jsonDecode(prefs.getString('aicove.ui_models.v1')!)
        as Map<String, dynamic>;
    expect(saved['context_window_tokens'], 36);
  });

  test(
      'autoReplySettings should migrate reminder toggle from legacy trigger config',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'openai',
          'displayName': 'OpenAI',
          'apiKeys': <String>['test-key'],
          'apiBaseUrl': 'https://api.example.com/v1',
          'enabled': true,
          'models': <String>['gpt-4o'],
          'visible_models': <String>['gpt-4o'],
          'hidden_models': <String>[],
          'capabilities': <String>['chat'],
        },
      ],
      'default_model': 'openai:gpt-4o',
      'default_chat_models': <String>['openai:gpt-4o'],
      'visible_models': <String>['gpt-4o'],
      'auto_reply_settings': <String, dynamic>{
        'enabled': true,
      },
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
      'aicove.plugins.trigger.config': jsonEncode(
        const <String, dynamic>{
          'enabled': false,
        },
      ),
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    expect(settings.autoReplySettings.allowAiSetReminders, isFalse);

    final prefs = await SharedPreferences.getInstance();
    final saved = jsonDecode(prefs.getString('aicove.ui_models.v1')!)
        as Map<String, dynamic>;
    expect(
      (saved['auto_reply_settings']
          as Map<String, dynamic>?)?['allow_ai_set_reminders'],
      isFalse,
    );
  });

  test('updateAutoReplySettings should persist reminder toggle', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    await notifier.updateAutoReplySettings(
      settings.autoReplySettings.copyWith(allowAiSetReminders: false),
    );

    final updated = container.read(appSettingsProvider).requireValue;
    expect(updated.autoReplySettings.allowAiSetReminders, isFalse);

    final prefs = await SharedPreferences.getInstance();
    final saved = jsonDecode(prefs.getString('aicove.ui_models.v1')!)
        as Map<String, dynamic>;
    expect(
      (saved['auto_reply_settings']
          as Map<String, dynamic>?)?['allow_ai_set_reminders'],
      isFalse,
    );
  });

  test(
      'provider max_context_tokens should survive normalization and override model defaults',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'openai',
          'displayName': 'OpenAI',
          'apiKeys': <String>[],
          'apiBaseUrl': 'https://api.example.com/v1',
          'enabled': true,
          'models': <String>['gpt-4o'],
          'visible_models': <String>['gpt-4o'],
          'hidden_models': <String>[],
          'capabilities': <String>['chat'],
          'max_context_tokens': 65536,
        },
      ],
      'default_model': 'openai:gpt-4o',
      'default_chat_models': <String>['openai:gpt-4o'],
      'visible_models': <String>['gpt-4o'],
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    final provider = settings.providers.firstWhere((p) => p.id == 'openai');

    expect(provider.maxContextTokens, 65536);
    expect(settings.getMaxContextTokens('openai:gpt-4o'), 65536);
  });

  test('model window follows the global context setting when not configured',
      () {
    final settings = mapUiModelsToAppSettings({'context_window_tokens': 1000000});

    // No hardcoded per-model table caps the user's setting.
    expect(settings.getMaxContextTokens('openai:gpt-4o'), 1000000);
    expect(settings.getMaxContextTokens('openai:deepseek-flash'), 1000000);
  });

  test('updateProviderParams should persist provider max_context_tokens',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'openai',
          'displayName': 'OpenAI',
          'apiKeys': <String>[],
          'apiBaseUrl': 'https://api.example.com/v1',
          'enabled': true,
          'models': <String>['gpt-4o'],
          'visible_models': <String>['gpt-4o'],
          'hidden_models': <String>[],
          'capabilities': <String>['chat'],
        },
      ],
      'default_model': 'openai:gpt-4o',
      'default_chat_models': <String>['openai:gpt-4o'],
      'visible_models': <String>['gpt-4o'],
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);
    await notifier.updateProviderParams(
      providerId: 'openai',
      maxContextTokens: 65536,
    );

    final settings = container.read(appSettingsProvider).requireValue;
    final provider = settings.providers.firstWhere((p) => p.id == 'openai');
    expect(provider.maxContextTokens, 65536);
    expect(settings.getMaxContextTokens('openai:gpt-4o'), 65536);
  });

  test('loading legacy provider model_type should scrub old field', () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'legacy',
          'displayName': '旧渠道',
          'apiKeys': <String>[],
          'apiBaseUrl': 'https://legacy.example/v1',
          'enabled': true,
          'models': <String>['text-embedding-3-small'],
          'visible_models': <String>['text-embedding-3-small'],
          'hidden_models': <String>[],
          'capabilities': <String>['chat'],
          'model_type': 'chat',
        },
      ],
      'model_types': <String, String>{
        'legacy:text-embedding-3-small': 'embedding',
      },
      'default_model': 'legacy:text-embedding-3-small',
      'visible_models': <String>['text-embedding-3-small'],
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    final provider = settings.providers.firstWhere((p) => p.id == 'legacy');
    expect(provider.capabilities, contains('embedding'));
    expect(provider.capabilities, isNot(contains('chat')));

    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString('aicove.ui_models.v1');
    expect(saved, isNotNull);
    expect(saved, isNot(contains('"model_type"')));
  });

  test('tts available models should exclude hidden voice-tagged models',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'voice',
          'displayName': '语音渠道',
          'apiKeys': <String>[],
          'apiBaseUrl': 'https://voice.example/v1',
          'enabled': true,
          'models': <String>['voice-public', 'voice-hidden', 'chat-model'],
          'visible_models': <String>['voice-public', 'chat-model'],
          'hidden_models': <String>['voice-hidden'],
          'capabilities': <String>['chat', 'tts'],
        },
      ],
      'model_types': <String, String>{
        'voice:voice-public': 'tts',
        'voice:voice-hidden': 'tts',
        'voice:chat-model': 'chat',
      },
      'default_model': 'voice:chat-model',
      'default_chat_models': <String>['voice:chat-model'],
      'visible_models': <String>['voice-public', 'chat-model'],
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);

    expect(
      settings.getProviderVisibleModelsByType(
        'voice',
        type: ModelType.tts,
      ),
      <String>['voice-public'],
    );
  });

  test('minimax speech models should infer as tts without explicit model_types',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'minimax',
          'displayName': 'MiniMax',
          'apiKeys': <String>['dummy-key'],
          'apiBaseUrl': 'https://api.minimaxi.com',
          'enabled': true,
          'models': <String>[
            'speech-2.8-hd',
            'speech-02-turbo',
            'abab7-chat-preview',
          ],
          'visible_models': <String>[
            'speech-2.8-hd',
            'speech-02-turbo',
            'abab7-chat-preview',
          ],
          'hidden_models': <String>[],
          'capabilities': <String>['chat', 'tts'],
          'custom_config': <String, dynamic>{'requestFormat': 'openai_tts'},
        },
      ],
      'default_model': 'minimax:abab7-chat-preview',
      'default_chat_models': <String>['minimax:abab7-chat-preview'],
      'visible_models': <String>[
        'speech-2.8-hd',
        'speech-02-turbo',
        'abab7-chat-preview',
      ],
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);

    expect(
      settings.getProviderVisibleModelsByType(
        'minimax',
        type: ModelType.tts,
      ),
      unorderedEquals(<String>['speech-2.8-hd', 'speech-02-turbo']),
    );
    expect(
      settings.getModelType('minimax:speech-2.8-hd'),
      ModelType.tts,
    );
    expect(
      settings.getModelType('minimax:speech-02-turbo'),
      ModelType.tts,
    );
  });

  test('updateEnhancedDialogueSettings persists values', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    await notifier.updateEnhancedDialogueSettings(
      const EnhancedDialogueSettings(
        enabled: true,
        systemPrompt: '增强系统提示词',
        bootstrapUserMessage: '增强任务消息',
        recentRounds: 5,
      ),
    );

    final settings = container.read(appSettingsProvider).requireValue;
    expect(settings.enhancedDialogueSettings.enabled, isTrue);
    expect(settings.enhancedDialogueSettings.systemPrompt, '增强系统提示词');
    expect(
      settings.enhancedDialogueSettings.bootstrapUserMessage,
      '增强任务消息',
    );
    expect(settings.enhancedDialogueSettings.recentRounds, 5);
  });

  test('updateCallFlowSettings persists values', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    await notifier.updateCallFlowSettings(
      const CallFlowSettings(
        mode: CallFlowMode.fast,
        modelTimeoutSeconds: 180,
        toolTimeoutSeconds: 20,
      ),
    );

    final settings = container.read(appSettingsProvider).requireValue;
    expect(settings.callFlowSettings.mode, CallFlowMode.fast);
    expect(settings.callFlowSettings.modelTimeoutSeconds, 180);
    expect(settings.callFlowSettings.toolTimeoutSeconds, 20);
  });

  test('call flow settings should migrate legacy stable mode to call', () {
    final settings = CallFlowSettings.fromJson(<String, dynamic>{
      'mode': 'stable',
    });

    expect(settings.mode, CallFlowMode.call);
  });

  test('fresh NovelAI provider should default to V5 Full and survive reload',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    var container = ProviderContainer();
    addTearDown(() => container.dispose());

    var settings = await container.read(appSettingsProvider.future);
    final provider = settings.providers.firstWhere((p) => p.id == 'novelai');
    expect(provider.visibleModels.first, 'nai-diffusion-5-full');
    expect(
      provider.visibleModels,
      <String>[
      'nai-diffusion-5-full',
      'nai-diffusion-5-curated',
      'nai-diffusion-4-5-full',
      'nai-diffusion-4-5-curated',
    ],
    );
    expect(provider.models, kNovelAiDefaultModels);
    expect(provider.customConfig['requestFormat'], 'novelai');
    expect(provider.customConfig['defaultImageModel'], 'nai-diffusion-5-full');

    final prefs = await SharedPreferences.getInstance();
    final saved = jsonDecode(prefs.getString('aicove.ui_models.v1')!)
        as Map<String, dynamic>;
    final savedProviders =
        (saved['providers'] as List).cast<Map<String, dynamic>>();
    final savedProvider =
        savedProviders.firstWhere((p) => p['id'] == 'novelai');
    expect(savedProvider.containsKey('customConfig'), isFalse,
        reason: '持久层应使用 custom_config 键');
    expect(
      (savedProvider['custom_config']
          as Map<String, dynamic>)['defaultImageModel'],
      'nai-diffusion-5-full',
    );
    expect(
      (saved['applied_migrations'] as List).cast<String>(),
      contains(kNovelAiV5FullDefaultMigrationId),
    );

    container.dispose();
    container = ProviderContainer();
    settings = await container.read(appSettingsProvider.future);
    final reloaded = settings.providers.firstWhere((p) => p.id == 'novelai');
    expect(reloaded.visibleModels.first, 'nai-diffusion-5-full');
    expect(reloaded.customConfig['defaultImageModel'], 'nai-diffusion-5-full');
    expect(reloaded.models, kNovelAiDefaultModels);
  });

  test('existing NovelAI provider should migrate historical default to V5 Full',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(
        _legacyNovelAiStore(defaultModel: 'nai-diffusion-4-5-full'),
      ),
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    final provider = settings.providers.firstWhere((p) => p.id == 'novelai');
    expect(provider.customConfig['defaultImageModel'], 'nai-diffusion-5-full');
    expect(provider.visibleModels.first, 'nai-diffusion-5-full');
    expect(provider.visibleModels, contains('nai-diffusion-4-5-curated'));
    expect(provider.models, kNovelAiDefaultModels);
    expect(provider.apiKeys, <String>['token-1']);
    expect(provider.apiBaseUrl, 'https://image.novelai.net');
    expect(provider.enabled, isTrue);
    expect(provider.capabilities, contains('image'));
    expect(provider.customConfig['unknown_custom_field'], 'keep-me');

    final prefs = await SharedPreferences.getInstance();
    final saved = jsonDecode(prefs.getString('aicove.ui_models.v1')!)
        as Map<String, dynamic>;
    expect(
      (saved['applied_migrations'] as List).cast<String>(),
      contains(kNovelAiV5FullDefaultMigrationId),
    );
  });

  test('V4.5 Curated and old preview alias defaults should migrate to V5 Full',
      () async {
    for (final historical in <String>[
      'nai-diffusion-4-5-curated',
      'nai-diffusion-4-5-curated-preview',
    ]) {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'aicove.ui_models.v1': jsonEncode(
          _legacyNovelAiStore(defaultModel: historical),
        ),
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final settings = await container.read(appSettingsProvider.future);
      final provider = settings.providers.firstWhere((p) => p.id == 'novelai');
      expect(
        provider.customConfig['defaultImageModel'],
        'nai-diffusion-5-full',
        reason: '历史默认值 $historical 应升级为 V5 Full',
      );
    }
  });

  test('explicit V3 Furry V3 V4 and custom defaults should be preserved',
      () async {
    for (final explicit in <String>[
      'nai-diffusion-3',
      'nai-diffusion-furry-3',
      'nai-diffusion-4-full',
      'nai-diffusion-4-curated-preview',
      'custom-image-model',
    ]) {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'aicove.ui_models.v1': jsonEncode(
          _legacyNovelAiStore(defaultModel: explicit),
        ),
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final settings = await container.read(appSettingsProvider.future);
      final provider = settings.providers.firstWhere((p) => p.id == 'novelai');
      expect(
        provider.customConfig['defaultImageModel'],
        explicit,
        reason: '明确选择的默认值 $explicit 应保留',
      );
      expect(
        provider.visibleModels,
        contains(explicit),
        reason: '明确默认值 $explicit 必须仍在 provider 可见模型中',
      );
      expect(provider.models, contains(explicit));
      expect(provider.capabilities, <String>['image']);
      expect(
        settings.getProviderVisibleModelsByType(
          'novelai',
          type: ModelType.image,
        ),
        contains(explicit),
        reason: '明确默认值 $explicit 必须仍能进入图片插件候选集',
      );
    }
  });

  test('NovelAI model update should normalize old alias before filtering',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingsProvider.future);
    await container.read(appSettingsProvider.notifier).updateProviderModels(
      providerId: 'novelai',
      allModels: const <String>[
        'nai-diffusion-4-5-curated-preview',
        'nai-diffusion-5-full',
      ],
      visibleModels: const <String>[
        'nai-diffusion-4-5-curated-preview',
      ],
    );

    final settings = container.read(appSettingsProvider).requireValue;
    final provider = settings.providers.firstWhere((p) => p.id == 'novelai');
    expect(
      provider.models,
      <String>['nai-diffusion-5-full', 'nai-diffusion-4-5-curated'],
    );
    expect(provider.visibleModels, <String>['nai-diffusion-4-5-curated']);
  });

  test('migration should apply to every NovelAI provider by id URL or format',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'novelai',
          'displayName': 'NovelAI A',
          'apiKeys': <String>['token-a'],
          'apiBaseUrl': 'https://image.novelai.net',
          'enabled': true,
          'models': <String>[
            'nai-diffusion-4-5-curated',
            'nai-diffusion-4-5-full'
          ],
          'visible_models': <String>['nai-diffusion-4-5-curated'],
          'hidden_models': <String>[],
          'capabilities': <String>['image'],
          'custom_config': <String, dynamic>{
            'requestFormat': 'novelai',
            'defaultImageModel': 'nai-diffusion-4-5-full',
          },
        },
        {
          'id': 'nai-proxy',
          'displayName': 'NovelAI Proxy',
          'apiKeys': <String>['token-b'],
          'apiBaseUrl': 'https://proxy.example.com/v1',
          'enabled': false,
          'models': <String>['nai-diffusion-4-5-curated'],
          'visible_models': <String>['nai-diffusion-4-5-curated'],
          'hidden_models': <String>[],
          'capabilities': <String>['image'],
          'custom_config': <String, dynamic>{
            'requestFormat': 'nai',
            'defaultImageModel': 'nai-diffusion-4-5-full',
          },
        },
        {
          'id': 'other',
          'displayName': 'NovelAI via URL',
          'apiKeys': <String>['token-c'],
          'apiBaseUrl': 'https://api.novelai.net',
          'enabled': true,
          'models': <String>['nai-diffusion-3'],
          'visible_models': <String>['nai-diffusion-3'],
          'hidden_models': <String>[],
          'capabilities': <String>['image'],
          'custom_config': <String, dynamic>{
            'defaultImageModel': 'nai-diffusion-4-5-full',
          },
        },
      ],
      'visible_models': <String>['nai-diffusion-4-5-curated'],
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    final byId = settings.providers.firstWhere((p) => p.id == 'novelai');
    final byFormat = settings.providers.firstWhere((p) => p.id == 'nai-proxy');
    final byUrl = settings.providers.firstWhere((p) => p.id == 'other');

    expect(byId.customConfig['defaultImageModel'], 'nai-diffusion-5-full');
    expect(byFormat.customConfig['defaultImageModel'], 'nai-diffusion-5-full');
    expect(byFormat.apiBaseUrl, 'https://proxy.example.com/v1',
        reason: '自定义 base URL 不应被改写');
    expect(byUrl.customConfig['defaultImageModel'], 'nai-diffusion-5-full');
    expect(byUrl.apiBaseUrl, 'https://image.novelai.net');
    expect(byUrl.visibleModels.first, 'nai-diffusion-5-full');
  });

  test(
      'migration should preserve keys base URL enabled capabilities and extras',
      () async {
    final store = <String, dynamic>{
      'providers': [
        {
          'id': 'novelai',
          'displayName': '我的 NovelAI',
          'apiKeys': <String>['token-x', 'token-y'],
          'apiBaseUrl': 'https://my-proxy.example.net',
          'enabled': true,
          'models': <String>['nai-diffusion-4-5-curated', 'nai-diffusion-3'],
          'visible_models': <String>['nai-diffusion-3'],
          'hidden_models': <String>['nai-diffusion-4-5-curated'],
          'capabilities': <String>['image'],
          'custom_config': <String, dynamic>{
            'requestFormat': 'novelai',
            'defaultImageModel': 'nai-diffusion-4-5-full',
            'image_parameters': <String, dynamic>{'custom_param': 1},
            'multi_key_enabled': true,
          },
          'temperature': 0.7,
          'max_context_tokens': 4096,
        },
      ],
      'visible_models': <String>['nai-diffusion-3'],
    };

    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(store),
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final settings = await container.read(appSettingsProvider.future);
    final provider = settings.providers.firstWhere((p) => p.id == 'novelai');
    expect(provider.customConfig['defaultImageModel'], 'nai-diffusion-5-full');
    expect(provider.apiKeys, <String>['token-x', 'token-y']);
    expect(provider.apiBaseUrl, 'https://my-proxy.example.net');
    expect(provider.enabled, isTrue);
    expect(provider.displayName, '我的 NovelAI');
    expect(provider.capabilities, <String>['image']);
    expect(provider.customConfig['image_parameters'],
        <String, dynamic>{'custom_param': 1});
    expect(provider.customConfig['multi_key_enabled'], isTrue);
    expect(provider.temperature, 0.7);
    expect(provider.maxContextTokens, 4096);
    expect(provider.visibleModels.first, 'nai-diffusion-5-full');
    expect(provider.visibleModels, contains('nai-diffusion-3'));
    expect(provider.hiddenModels, <String>['nai-diffusion-4-5-curated']);
  });

  test('migration is idempotent and later user changes survive reload',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'aicove.ui_models.v1': jsonEncode(
        _legacyNovelAiStore(defaultModel: 'nai-diffusion-4-5-full'),
      ),
    });

    var container = ProviderContainer();
    addTearDown(() => container.dispose());

    var settings = await container.read(appSettingsProvider.future);
    var provider = settings.providers.firstWhere((p) => p.id == 'novelai');
    expect(provider.customConfig['defaultImageModel'], 'nai-diffusion-5-full');

    // 迁移后用户改回 V3 默认并调整可见模型顺序。
    await container.read(appSettingsProvider.notifier).editProvider(
      providerId: 'novelai',
      customConfig: const <String, dynamic>{
        'requestFormat': 'novelai',
        'defaultImageModel': 'nai-diffusion-3',
      },
    );
    await container.read(appSettingsProvider.notifier).updateProviderModels(
      providerId: 'novelai',
      allModels: const <String>[
        'nai-diffusion-3',
        'nai-diffusion-5-full',
        'nai-diffusion-4-5-curated',
      ],
      visibleModels: const <String>[
        'nai-diffusion-3',
        'nai-diffusion-5-full',
      ],
    );
    container.dispose();

    container = ProviderContainer();
    settings = await container.read(appSettingsProvider.future);
    provider = settings.providers.firstWhere((p) => p.id == 'novelai');
    expect(provider.customConfig['defaultImageModel'], 'nai-diffusion-3');
    expect(
      provider.visibleModels,
      <String>['nai-diffusion-3', 'nai-diffusion-5-full'],
    );
  });

  test('expandAudioText should default to true and persist toggle', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final initial = await container.read(appSettingsProvider.future);
    expect(initial.expandAudioText, isTrue);

    final notifier = container.read(appSettingsProvider.notifier);
    await notifier.setExpandAudioText(false);

    expect(
      container.read(appSettingsProvider).requireValue.expandAudioText,
      isFalse,
    );

    await notifier.setExpandAudioText(true);
    expect(
      container.read(appSettingsProvider).requireValue.expandAudioText,
      isTrue,
    );
  });

  test('writes started together all land', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    // Each write reads, merges and saves the whole store; unordered, the
    // later save would put back what the earlier one changed.
    await Future.wait([
      notifier.setUserName('小雪'),
      notifier.setHideUserAvatar(true),
      notifier.setExpandAudioText(true),
      notifier.setCompactionModel('deepseek:deepseek-flash'),
    ]);

    final reloaded = ProviderContainer();
    addTearDown(reloaded.dispose);
    final settings = await reloaded.read(appSettingsProvider.future);
    expect(settings.userName, '小雪');
    expect(settings.hideUserAvatar, isTrue);
    expect(settings.expandAudioText, isTrue);
    expect(settings.compactionModel, 'deepseek:deepseek-flash');
  });

  test('a material change inside a held write does not deadlock', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(appSettingsProvider.future);
    final notifier = container.read(appSettingsProvider.notifier);

    // An undo holds the lock while a manual change queues behind it, then
    // writes the material itself.
    final held = Completer<void>();
    final queued = Completer<void>();
    final undo = notifier.transaction(() async {
      held.complete();
      await queued.future;
      await notifier.setSurfaceMaterial(MoeSurfaceMaterial.frosted);
    });
    await held.future;
    final manual = notifier.setSurfaceMaterial(MoeSurfaceMaterial.solid);
    queued.complete();
    await Future.wait([undo, manual]).timeout(const Duration(seconds: 5));
    expect(
      container.read(appSettingsProvider).value!.glassEffectEnabled,
      isFalse,
    );
  });
}

Map<String, dynamic> _legacyNovelAiStore({
  String defaultModel = 'nai-diffusion-4-5-full',
  List<String> models = const <String>[
    'nai-diffusion-4-5-curated',
    'nai-diffusion-4-5-full',
    'nai-diffusion-3',
  ],
  List<String> visible = const <String>['nai-diffusion-4-5-curated'],
  Map<String, dynamic>? customConfig,
}) {
  return <String, dynamic>{
    'providers': [
      {
        'id': 'novelai',
        'displayName': 'NovelAI',
        'apiKeys': <String>['token-1'],
        'apiBaseUrl': 'https://image.novelai.net',
        'enabled': true,
        'models': models,
        'visible_models': visible,
        'hidden_models': <String>[],
        'capabilities': <String>['image'],
        'custom_config': customConfig ??
            <String, dynamic>{
              'requestFormat': 'novelai',
              'defaultImageModel': defaultModel,
              'unknown_custom_field': 'keep-me',
            },
      },
    ],
    'visible_models': visible,
    'model_types': <String, String>{
      'novelai:custom-image-model': 'image',
    },
  };
}
