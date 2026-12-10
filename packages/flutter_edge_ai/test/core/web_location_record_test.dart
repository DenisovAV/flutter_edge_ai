// A web record keeps where its install stored the bytes (B124): the
// location round-trips with the record, a record without one (2.8's) reads
// as before, and a `location` that is not text is a later release's record,
// kept as it is. 2.8's reader reads known keys only (its ModelInfo.fromJson
// at the v2.8.0 tag), so it ignores the key.
import 'dart:convert';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' show ModelSource;
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/model_management/web_location.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

ModelInfo _record({String? webLocation}) => ModelInfo(
  id: 'm.task',
  source: ModelSource.network('https://a.example/m.task'),
  installedAt: DateTime.utc(2026, 12, 9),
  sizeBytes: -1,
  type: ModelType.inference,
  hasLoraWeights: false,
  webLocation: webLocation,
);

void main() {
  group('the record', () {
    test('keeps its location through JSON', () {
      const location = 'opfs:m.task';
      final json = _record(webLocation: location).toJson();

      expect(json['location'], location);
      expect(ModelInfo.fromJson(json).webLocation, location);
    });

    test('without a location writes no key, and reads back without one', () {
      final json = _record().toJson();

      expect(json.containsKey('location'), isFalse);
      expect(ModelInfo.fromJson(json).webLocation, isNull);
    });

    test('a location that is not text is a later release\'s record', () {
      final json = _record().toJson()..['location'] = {'kind': 'opfs'};

      expect(
        () => ModelInfo.fromJson(json),
        throwsA(isA<UnknownModelRecordException>()),
      );
      expect(ModelInfo.isForeignRecord(json, 'm.task'), isTrue);
    });

    test('such a record is kept, neither read nor deleted', () async {
      final json = _record().toJson()..['location'] = 3;
      SharedPreferences.setMockInitialValues({
        'model_m.task': jsonEncode(json),
        'model_index': jsonEncode(['m.task']),
      });
      final records = SharedPreferencesModelRepository();

      expect(await records.loadModel('m.task'), isNull);
      expect(await records.listInstalled(), isEmpty);
      await records.deleteModel('m.task');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('model_m.task'), jsonEncode(json));
    });
  });

  group('the location', () {
    for (final location in [
      WebCacheLocation('flutter_gemma_models', 'https://a.example/m|x'),
      WebOpfsLocation('dir name|x.task'),
      WebOpfsLocation('Modèle 50%.task'),
      WebOpfsLocation('m%2520.task'),
      const WebNoLocation(),
    ]) {
      test('${location.runtimeType} round-trips', () {
        final parsed = WebLocation.parse(location.encode());

        expect(parsed.runtimeType, location.runtimeType);
        expect(parsed.encode(), location.encode());
        if (location case WebCacheLocation(:final cacheName, :final key)) {
          parsed as WebCacheLocation;
          expect((parsed.cacheName, parsed.key), (cacheName, key));
        }
        if (location case WebOpfsLocation(:final name)) {
          expect((parsed as WebOpfsLocation).name, name);
        }
      });
    }

    for (final text in [
      '',
      'opfs:',
      'cache:',
      'cache:only-a-name',
      'cache:a|b|c',
      'blob:x',
      'NONE',
      'opfs:%E0%A4%A',
      // Text encode() would not write: a second text of one location.
      'opfs:a b',
      'opfs:%2e',
      'cache:x|https://a/m',
      // A path, not a root file.
      'opfs:a/b',
      'opfs:a%2Fb',
      'none:x',
    ]) {
      test('"$text" is refused', () {
        expect(() => WebLocation.parse(text), throwsFormatException);
      });
    }

    test('the text it reads is the text it writes', () {
      for (final text in [
        'none',
        'opfs:m.task',
        'opfs:Mod%C3%A8le%2050%25.task',
        'cache:flutter_gemma_models|https%3A%2F%2Fa.example%2Fm.task',
      ]) {
        expect(WebLocation.parse(text).encode(), text, reason: text);
      }
    });

    test('its fields are never empty, nor a path', () {
      expect(() => WebOpfsLocation(''), throwsArgumentError);
      expect(() => WebOpfsLocation('a/b'), throwsArgumentError);
      expect(() => WebCacheLocation('', 'k'), throwsArgumentError);
      expect(() => WebCacheLocation('c', ''), throwsArgumentError);
    });
  });

  test('opfsFileNameOf flattens a record name one-to-one', () {
    expect(opfsFileNameOf('model.task'), 'model.task');
    expect(opfsFileNameOf('custom.net/model.onnx'), 'custom.net%2Fmodel.onnx');
    expect(
      opfsFileNameOf('custom.net%2Fmodel.onnx'),
      isNot(opfsFileNameOf('custom.net/model.onnx')),
    );
    WebOpfsLocation(opfsFileNameOf('custom.net/model.onnx'));
  });
}
