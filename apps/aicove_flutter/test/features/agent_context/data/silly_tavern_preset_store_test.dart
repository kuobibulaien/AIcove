import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:aicove_flutter/src/features/agent_context/data/silly_tavern_preset_store.dart';

const _presetWithRegex = '''
{
  "extensions":{"regex_scripts":[{"id":"r1","findRegex":"x","replaceString":"y","placement":[2]}]},
  "prompts":[{"identifier":"chatHistory","marker":true}],
  "prompt_order":[{"order":[{"identifier":"chatHistory","enabled":true}]}]
}
''';

void main() {
  test(
    'imports atomically and round-trips raw preset with stable id',
    () async {
      final temp = await Directory.systemTemp.createTemp('aicove_st_store_');
      addTearDown(() async {
        if (await temp.exists()) await temp.delete(recursive: true);
      });
      final store = SillyTavernPresetStore(
        documentsDirectoryResolver: () async => temp,
      );
      const source = '''
{
  "name":"Round Trip",
  "prompts":[
    {"identifier":"main","role":"system","content":"hello"},
    {"identifier":"chatHistory","marker":true}
  ],
  "prompt_order":[{"order":[
    {"identifier":"main","enabled":true},
    {"identifier":"chatHistory","enabled":true}
  ]}]
}
''';

      final imported = await store.importSource(
        source,
        sourceFileName: 'round-trip.json',
      );
      final importedAgain = await store.importSource(
        source,
        sourceFileName: 'renamed.json',
      );
      final loaded = await store.get(imported.id);
      final listed = await store.list();

      expect(importedAgain.id, imported.id);
      expect(loaded?.name, 'Round Trip');
      expect(loaded?.rawPreset['prompts'], isA<List>());
      expect(listed.map((preset) => preset.id), <String>[imported.id]);
      final files = await Directory(
        '${temp.path}/aicove/sillytavern_presets',
      ).list().toList();
      expect(files.whereType<File>(), hasLength(1));
      expect(files.single.path, endsWith('${imported.id}.json'));
    },
  );

  test('missing or malformed ids return null for runtime fallback', () async {
    final temp = await Directory.systemTemp.createTemp('aicove_st_missing_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    final store = SillyTavernPresetStore(
      documentsDirectoryResolver: () async => temp,
    );

    expect(await store.get('not-a-preset'), isNull);
    expect(await store.get('st_preset_aaaaaaaaaaaaaaaaaaaaaaaa'), isNull);
  });

  test('corrupt stored file is ignored and backed up on reimport', () async {
    final temp = await Directory.systemTemp.createTemp('aicove_st_corrupt_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    final directory = Directory('${temp.path}/aicove/sillytavern_presets');
    await directory.create(recursive: true);
    final store = SillyTavernPresetStore(
      documentsDirectoryResolver: () async => temp,
    );
    final id = store
        .previewSource(_presetWithRegex, sourceFileName: 'corrupt.json')
        .id;
    await File('${directory.path}/$id.json').writeAsString('{broken');

    expect(await store.get(id), isNull);
    expect(await store.list(), isEmpty);

    final rebuilt = await store.importSource(
      _presetWithRegex,
      sourceFileName: 'corrupt.json',
    );
    expect(rebuilt.id, id);
    expect(rebuilt.regexAuthorized, isTrue);
    expect((await store.get(id))?.regexAuthorized, isTrue);
    final backup = await directory
        .list()
        .where(
          (entry) =>
              entry.path.startsWith('${directory.path}/$id.json.corrupt-'),
        )
        .single;
    expect(await File(backup.path).readAsString(), '{broken');
  });

  test('preview and new import default to regex authorization', () async {
    final temp = await Directory.systemTemp.createTemp('aicove_st_auth_');
    addTearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });
    final store = SillyTavernPresetStore(
      documentsDirectoryResolver: () async => temp,
    );
    final preview = store.previewSource(
      _presetWithRegex,
      sourceFileName: 'authorized.json',
    );
    expect(preview.regexAuthorized, isTrue);

    final imported = await store.importSource(
      _presetWithRegex,
      sourceFileName: 'authorized.json',
    );
    expect(imported.regexAuthorized, isTrue);
    expect((await store.get(imported.id))?.regexAuthorized, isTrue);
  });

  test(
    'reimport preserves revoked authorization unless explicitly set',
    () async {
      final temp = await Directory.systemTemp.createTemp('aicove_st_reimport_');
      addTearDown(() => temp.delete(recursive: true));
      final store = SillyTavernPresetStore(
        documentsDirectoryResolver: () async => temp,
      );
      final imported = await store.importSource(
        _presetWithRegex,
        sourceFileName: 'reimport.json',
      );

      expect(await store.setRegexAuthorization(imported.id, false), isTrue);
      expect((await store.get(imported.id))?.regexAuthorized, isFalse);

      final reimported = await store.importSource(
        _presetWithRegex,
        sourceFileName: 'reimport.json',
      );
      expect(reimported.regexAuthorized, isFalse);
      expect((await store.get(imported.id))?.regexAuthorized, isFalse);

      final authorized = await store.importSource(
        _presetWithRegex,
        sourceFileName: 'reimport.json',
        regexAuthorized: true,
      );
      expect(authorized.regexAuthorized, isTrue);
      expect((await store.get(imported.id))?.regexAuthorized, isTrue);
    },
  );

  test(
    'standalone regex import persists both script and authorization',
    () async {
      final temp = await Directory.systemTemp.createTemp('aicove_st_regex_');
      addTearDown(() => temp.delete(recursive: true));
      final store = SillyTavernPresetStore(
        documentsDirectoryResolver: () async => temp,
      );
      final imported = await store.importSource(
        _presetWithRegex,
        sourceFileName: 'standalone.json',
        regexAuthorized: false,
      );
      expect((await store.get(imported.id))?.regexAuthorized, isFalse);

      await store.importRegex(
        imported.id,
        '{"id":"r2","findRegex":"a","replaceString":"b"}',
      );

      final loaded = (await store.get(imported.id))!;
      expect(loaded.regexAuthorized, isTrue);
      expect(loaded.regexScripts.map((script) => script.id), contains('r2'));
    },
  );
}
