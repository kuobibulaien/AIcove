import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aicove_flutter/src/core/media/media_asset.dart';
import 'package:aicove_flutter/src/core/media/media_store.dart';
import 'package:aicove_flutter/src/features/plugins/prompts/prompt_pack.dart';
import 'package:aicove_flutter/src/features/plugins/prompts/prompt_pack_store.dart';
import 'package:aicove_flutter/src/features/sync/data/cloud_document.dart';
import 'package:aicove_flutter/src/features/sync/data/cloud_media_codec.dart';
import 'package:flutter_test/flutter_test.dart';

const _mib = 1024 * 1024;

CloudLocalDocument _preset(String body) =>
    CloudLocalDocument('plugin_presets', 'preset', {
      'storage': 'file',
      'root': 'presets',
      'path': 'preset.json',
      'json_value': body,
    });

void main() {
  late Directory temporary;
  late MediaStore media;
  late CloudMediaCodec codec;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('cloud-external-body-');
    media = MediaStore(temporary, 'test-device');
    codec = CloudMediaCodec(media);
  });

  tearDown(() async {
    await media.close();
    await temporary.delete(recursive: true);
  });

  test(
    'large preset and Prompt Pack preserve exact bytes in a small wire map',
    () async {
      final text = '词' * (1400 * 1024);
      final pack = PromptPack(
        id: 'pack',
        pluginId: 'image',
        name: 'Pack',
        sections: [
          PromptSection(
            id: 'prompt',
            scope: 'inline',
            title: 'Prompt',
            text: text,
          ),
        ],
      );
      for (final document in [
        _preset(' { "prompt": "$text" }\n'),
        CloudLocalDocument('settings', 'pack-library', {
          'storage': 'preference',
          'key': PreferencesPromptPackStore.storageKey,
          'json_value': jsonEncode({
            'packs': [pack.toJson()],
          }),
        }),
      ]) {
        final body = document.payload['json_value'] as String;
        final bytes = utf8.encode(body);
        expect(bytes.length, greaterThan(4 * _mib));

        final wire = await codec.encode(document);
        expect(utf8.encode(jsonEncode(wire.payload)).length, lessThan(4096));
        expect(wire.payload.containsKey('json_value'), isFalse);
        final id = wire.mediaIds.single;
        expect(CloudMediaCodec.externalBodyId(wire.payload), id);
        expect(wire.payload['json_value_media'], 'aicove-media://$id');
        expect(wire.payload['json_value_bytes'], bytes.length);
        expect(wire.payload['json_value_sha256'], id);
        CloudMediaCodec.validateWirePaths(wire.payload);

        final file = await media.original(id, allowDownload: false);
        expect(file.path, '${media.root.path}/assets/$id/original.json');
        expect(await file.readAsBytes(), bytes);
        expect((await media.load(id))!.asset.mimeType, 'application/json');
        expect((await media.load(id))!.asset.originalRequired, isTrue);
        expect(
          await codec.decode(document.kind, wire.payload),
          document.payload,
        );
      }
    },
  );

  test(
    'exact threshold stays inline; wire escaping can cross the threshold',
    () async {
      final inline = _preset(' ' * (2 * _mib - 1024));
      final exactWire = _preset(
        'a' * (2 * _mib - jsonEncode(_preset('').payload).length),
      );
      for (final document in [inline, exactWire]) {
        final wire = await codec.encode(document);
        expect(wire.payload, document.payload);
        expect(wire.mediaIds, isEmpty);
      }

      final escaped = _preset('\n' * _mib);
      final wire = await codec.encode(escaped);
      expect(wire.mediaIds, hasLength(1));
      expect(wire.payload['json_value_bytes'], _mib);
      expect(await codec.decode(escaped.kind, wire.payload), escaped.payload);
    },
  );

  test(
    'oversized originals are refused before any file is registered',
    () async {
      await expectLater(
        media.registerBytes(
          Uint8List(128 * _mib + 1),
          mimeType: 'application/json',
          createdAtMs: 0,
        ),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'limit',
            contains('128 MiB'),
          ),
        ),
      );
      expect(await media.records().length, 0);
    },
  );

  test('identical concurrent large bodies share one original', () async {
    final one = _preset('a' * (2 * _mib + 1));
    final two = CloudLocalDocument('plugin_presets', 'another', {
      ...one.payload,
      'path': 'another.json',
    });
    final results = await Future.wait([codec.encode(one), codec.encode(two)]);
    expect(results[0].mediaIds, results[1].mediaIds);
    expect(await media.records().length, 1);
    final files = await Directory(
      '${media.root.path}/assets',
    ).list(recursive: true).where((entry) => entry is File).toList();
    expect(files, hasLength(1));
  });

  test(
    'tampered and missing bodies are rejected without downloading',
    () async {
      final preset = _preset('a' * (2 * _mib + 1));
      final wire = await codec.encode(preset);
      final id = wire.mediaIds.single;
      final file = await media.original(id, allowDownload: false);
      await file.writeAsString('b${'a' * (2 * _mib)}');
      media.downloadBlob = (_, _) async => fail('decode must not download');

      final unavailable = throwsA(
        isA<CloudExternalBodyUnavailable>().having(
          (e) => e.mediaId,
          'media ID',
          id,
        ),
      );
      await expectLater(codec.decode(preset.kind, wire.payload), unavailable);
      await file.delete();
      await expectLater(codec.decode(preset.kind, wire.payload), unavailable);
    },
  );

  test('rejects invalid metadata and bytes that are not UTF-8', () async {
    final asset = (await media.registerBytes(
      Uint8List.fromList([0xff]),
      mimeType: 'application/json',
      createdAtMs: 0,
    )).asset;
    final payload = {
      'json_value_media': asset.reference,
      'json_value_bytes': asset.byteLength,
      'json_value_sha256': asset.id,
    };
    expect(CloudMediaCodec.externalBodyId({}), isNull);
    expect(
      () => CloudMediaCodec.externalBodyId({'json_value_bytes': 1}),
      throwsFormatException,
    );
    for (final invalid in [
      {'json_value_media': '${asset.reference}/other'},
      {'json_value_sha256': 'b' * 64},
      {'json_value_bytes': 0},
      {'json_value_bytes': MediaStore.maxBlobBytes + 1},
      {'json_value': 'conflicting inline body'},
    ]) {
      expect(
        () => CloudMediaCodec.validateWirePaths({...payload, ...invalid}),
        throwsFormatException,
      );
    }
    await expectLater(
      codec.decode('plugin_presets', payload),
      throwsA(isA<CloudExternalBodyUnavailable>()),
    );
  });

  test(
    'repair replaces only managed JSON and removes failed download files',
    () async {
      final bytes = utf8.encode('{"text":"original"}');
      final stored = await media.registerBytes(
        bytes,
        mimeType: 'application/json',
        createdAtMs: 0,
      );
      final id = stored.asset.id;
      final asset = MediaAsset.fromJson({
        ...stored.asset.toJson(),
        'original_blob': id,
      });
      await media.receive(asset, now: DateTime(2026), download: false);
      final original = File(stored.originalPath!);
      await original.writeAsString('changed');

      media.downloadBlob = (_, target) async {
        await target.writeAsString('partial');
        throw const FileSystemException('download stopped');
      };
      await expectLater(
        media.original(id),
        throwsA(isA<FileSystemException>()),
      );
      media.downloadBlob = (_, target) => target.writeAsString('wrong bytes');
      await expectLater(media.original(id), throwsFormatException);
      expect(await original.readAsString(), 'changed');
      expect(await original.parent.list().map((entry) => entry.path).toList(), [
        original.path,
      ]);

      media.downloadBlob = (digest, target) async {
        expect(digest, id);
        await target.writeAsBytes(bytes);
      };
      expect(await (await media.original(id)).readAsBytes(), bytes);

      final chosen = File('${temporary.path}/chosen.json');
      await chosen.writeAsString('user edits');
      await media.save(LocalMedia(asset, originalPath: chosen.path));
      media.downloadBlob = (_, _) async => fail('must not replace a user file');
      await expectLater(
        media.original(id),
        throwsA(isA<FileSystemException>()),
      );
      expect(await chosen.readAsString(), 'user edits');
    },
  );
}
