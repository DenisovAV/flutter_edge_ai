// The generated catalog: its one MobileNetV3-small variant is what the
// registry pins, and a snapshot of where it runs for the website
// (model_registry/snapshots/flutter_edge_ai_mediapipe.json; write it with
// UPDATE_GOLDENS=1 flutter test test/catalog/mediapipe_catalog_test.dart).

import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai_mediapipe/flutter_edge_ai_mediapipe.dart';
import 'package:flutter_edge_ai_mediapipe/src/catalog/mediapipe_catalog.dart'
    show debugMediaPipeCatalogHost, mediaPipeMacOsMajor;
import 'package:flutter_test/flutter_test.dart';

void main() {
  final variant = MediaPipeEmbedders.mobilenetV3Small.generic;

  test('the macOS major version is read on macOS only', () {
    if (Platform.isMacOS) {
      final major = mediaPipeMacOsMajor;
      expect(major, isNotNull, reason: Platform.operatingSystemVersion);
      // "Version 27.0.1 (Build 26A434)": the major is the first number.
      expect(
        Platform.operatingSystemVersion,
        matches(RegExp('^\\D*$major\\.')),
        reason: 'the major is the first number of the version',
      );
    } else {
      expect(mediaPipeMacOsMajor, isNull);
    }
  });

  test('MobileNetV3-small is an image-only embedder with no tokenizer', () {
    expect(variant.id, 'mobilenet-v3-small/generic');
    expect(variant.catalogName, 'flutter_edge_ai_mediapipe');
    expect(variant.modalities, {EmbeddingModality.image});
    expect(variant.tokenizer, isNull);
    expect(variant.maxInputTokens, isNull);
    expect(variant.dimension, 1024);
    expect(variant.preferredBackend, isNull);
    expect(variant.files, [variant.model]);
    expect(variant.imageRagProfileId, variant.ragProfileId);
  });

  test('the file is pinned to its Hugging Face commit', () {
    final f = variant.model;
    expect(
      f.repo,
      'litert-community/MediaPipe-ImageEmbedder-MobileNet-V3-Small',
    );
    expect(f.revision, '45a8f4237a3175e9d580be1e267b10681f323813');
    expect(f.path, 'mobilenet_v3_small.tflite');
    expect(
      f.sha256,
      'bbbb4c51a55a53905af1daec995ca1aae355046f8839bb8c9f5ce9271394bc40',
    );
    expect(f.sizeBytes, 4117670);
    expect(f.installFilename, 'mobilenet-v3-small__rev-45a8f4237a31.tflite');
    expect(f.gated, isFalse);
  });

  test('install names carry no reserved mediapipe- prefix', () {
    // The prefix is reserved for the connector's EmbeddingGemma 2 files; the
    // LiteRT backend refuses anything that starts with it.
    expect(variant.model.installFilename, isNot(startsWith('mediapipe-')));
  });

  group('with the catalog host pinned', () {
    // variantFor skips a variant that runs nowhere on the host, so the
    // answer depends on the machine the test runs on unless it is pinned.
    setUp(() => debugMediaPipeCatalogHost = () => 'macos_arm64');
    tearDown(() => debugMediaPipeCatalogHost = null);

    test('catalog, byId and variantFor agree', () {
      expect(MediaPipeEmbedders.catalog.name, 'flutter_edge_ai_mediapipe');
      expect(MediaPipeEmbedders.catalog.models, MediaPipeEmbedders.all);
      expect(
        MediaPipeEmbedders.byId('mobilenet-v3-small'),
        MediaPipeEmbedders.mobilenetV3Small,
      );
      expect(MediaPipeEmbedders.byId('nope'), isNull);
      expect(
        MediaPipeEmbedders.catalog.variantById('mobilenet-v3-small/generic'),
        variant,
      );
      expect(
        MediaPipeEmbedders.mobilenetV3Small.variantFor(
          backend: PreferredBackend.cpu,
        ),
        variant,
      );
      expect(
        MediaPipeEmbedders.mobilenetV3Small.variantFor(
          backend: PreferredBackend.gpu,
        ),
        isNull,
        reason: 'the connector runs it on the CPU only',
      );
    });
  });

  test('the snapshot of every variant on every host', () {
    final snapshot = {
      for (final m in MediaPipeEmbedders.all)
        for (final v in m.variants)
          v.id: {
            for (final host in const <String?>[
              'android_arm64',
              'ios_arm64',
              'macos_arm64',
              'linux_x64',
              'linux_arm64',
              'windows_x64',
              null,
            ])
              host ?? 'web': _backendsOn(host, v),
          },
    };
    final actual =
        '${const JsonEncoder.withIndent('  ').convert({'package': 'flutter_edge_ai_mediapipe', 'backends_here': snapshot})}\n';
    final golden = File(
      '../../model_registry/snapshots/flutter_edge_ai_mediapipe.json',
    );
    if (Platform.environment['UPDATE_GOLDENS'] == '1') {
      if ((Platform.environment['CI'] ?? '').isNotEmpty) {
        fail('UPDATE_GOLDENS=1 is refused while CI is set');
      }
      golden
        ..createSync(recursive: true)
        ..writeAsStringSync(actual);
      return;
    }
    expect(actual, golden.readAsStringSync());
  });
}

List<String> _backendsOn(String? host, MediaPipeEmbedderVariant variant) {
  debugMediaPipeCatalogHost = () => host;
  try {
    return [
      for (final b in PreferredBackend.values)
        if (variant.backendsHere.contains(b)) b.name,
    ];
  } finally {
    debugMediaPipeCatalogHost = null;
  }
}
