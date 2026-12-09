// A web record keeps where its install stored the bytes (B124): the
// location round-trips with the record, a record without one (2.8's) reads
// as before, and 2.8's reader, which reads known keys only, ignores it.
import 'package:flutter_edge_ai/flutter_edge_ai.dart' show ModelSource;
import 'package:flutter_edge_ai/src/model_management/web_location.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';
import 'package:flutter_test/flutter_test.dart';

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

    test('a location that is not a string is a malformed record', () {
      final json = _record().toJson()..['location'] = 3;

      expect(() => ModelInfo.fromJson(json), throwsFormatException);
    });
  });

  group('the location', () {
    for (final location in [
      const WebCacheLocation('flutter_gemma_models', 'https://a.example/m|x'),
      const WebOpfsLocation('dir name|x.task'),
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
    ]) {
      test('"$text" is refused', () {
        expect(() => WebLocation.parse(text), throwsFormatException);
      });
    }
  });
}
