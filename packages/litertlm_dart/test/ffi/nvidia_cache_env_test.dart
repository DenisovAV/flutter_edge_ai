// NVIDIA's engine caches under the engine's cacheDir: the three variables
// LiteRT-LM's SetDefaultNvidiaCacheLocations would otherwise point next to
// the model file, set for the process before an NVIDIA NPU create.
import 'dart:io';

import 'package:litertlm_dart/src/ffi/nvidia_cache_env.dart';
import 'package:test/test.dart';

/// A process environment in a map.
final class _Env implements NvidiaProcessEnvironment {
  _Env([Map<String, String>? initial]) : values = {...?initial};

  final Map<String, String> values;

  @override
  String? operator [](String name) => values[name];

  @override
  void set(String name, String value) => values[name] = value;
}

void main() {
  late Directory root;
  setUp(() {
    root = Directory.systemTemp.createTempSync('nvidia_cache_');
    debugResetNvidiaCacheLocations();
  });
  tearDown(() => root.deleteSync(recursive: true));

  NvidiaCacheOutcome apply(
    _Env env, {
    String os = 'linux',
    String? cacheDir,
    String model = '/models/gemma.litertlm',
    String Function(String)? shortPath,
    List<String>? warnings,
  }) => setNvidiaCacheLocationsIn(
    env,
    modelPath: model,
    cacheDir: cacheDir ?? root.path,
    operatingSystem: os,
    shortPath: shortPath ?? (p) => p,
    warn: (m) => warnings?.add(m),
    log: (_) {},
  );

  test('the AOT and runtime caches under cacheDir/nvidia, created; the model '
      'path names the engine', () {
    final env = _Env();
    expect(apply(env), NvidiaCacheOutcome.set);
    final aot = '${root.path}/nvidia/tensorrt_aot';
    final runtime = '${root.path}/nvidia/dispatch_runtime';
    expect(env.values, {
      nvidiaAotModelPathVariable: '/models/gemma.litertlm',
      nvidiaAotCacheDirVariable: aot,
      nvidiaRuntimeCacheDirVariable: runtime,
    });
    expect(Directory(aot).existsSync(), isTrue);
    expect(Directory(runtime).existsSync(), isTrue);
  });

  test("the app's own values are kept, any of the five names; this "
      "package's earlier values are replaced", () {
    for (final name in [
      ...nvidiaCacheVariables,
      ...nvidiaOlderCacheVariables,
    ]) {
      final env = _Env({name: '/app/chosen'});
      expect(apply(env), NvidiaCacheOutcome.keptEnvironment, reason: name);
      expect(env.values, {name: '/app/chosen'}, reason: name);
    }
    final env = _Env();
    apply(env, model: '/models/a.litertlm');
    final other = Directory('${root.path}/other')..createSync();
    expect(
      apply(env, model: '/models/b.litertlm', cacheDir: other.path),
      NvidiaCacheOutcome.set,
    );
    expect(env[nvidiaAotModelPathVariable], '/models/b.litertlm');
    expect(env[nvidiaAotCacheDirVariable], '${other.path}/nvidia/tensorrt_aot');
  });

  test('windows: a path outside ASCII goes as its 8.3 short form', () {
    final env = _Env();
    String short(String p) => p.replaceAll('Сергей', 'D0AB~1');
    final wide = Directory('${root.path}/Сергей')..createSync();
    expect(
      apply(
        env,
        os: 'windows',
        cacheDir: wide.path,
        model: r'C:\Users\Сергей\m.litertlm',
        shortPath: short,
      ),
      NvidiaCacheOutcome.set,
    );
    for (final v in env.values.values) {
      expect(v.codeUnits.every((c) => c < 0x80), isTrue, reason: v);
    }
  });

  test('windows: a cacheDir with no ASCII form keeps no engine cache, says '
      'so in release, and still names the model, so LiteRT-LM never falls '
      'back to the model folder', () {
    final env = _Env();
    final warnings = <String>[];
    final wide = Directory('${root.path}/Сергей')..createSync();
    expect(
      apply(
        env,
        os: 'windows',
        cacheDir: wide.path,
        model: r'C:\models\m.litertlm',
        shortPath: (p) => p,
        warnings: warnings,
      ),
      NvidiaCacheOutcome.noCache,
    );
    expect(env.values, {nvidiaAotModelPathVariable: r'C:\models\m.litertlm'});
    expect(warnings.single, contains('rebuilt at every load'));
  });

  test('windows: neither the cacheDir nor the model has an ASCII form: '
      'nothing set (LiteRT-LM itself keeps no cache for such a model)', () {
    final env = _Env();
    final warnings = <String>[];
    final wide = Directory('${root.path}/Сергей')..createSync();
    expect(
      apply(
        env,
        os: 'windows',
        cacheDir: wide.path,
        model: r'C:\Сергей\m.litertlm',
        shortPath: (p) => p,
        warnings: warnings,
      ),
      NvidiaCacheOutcome.noCache,
    );
    expect(env.values, isEmpty);
    expect(warnings.single, contains('rebuilt at every load'));
  });

  test('a cacheDir that cannot be written keeps no cache and names the model '
      'only', () {
    final env = _Env();
    final warnings = <String>[];
    final file = File('${root.path}/not-a-dir')..writeAsStringSync('x');
    expect(
      apply(env, cacheDir: file.path, warnings: warnings),
      NvidiaCacheOutcome.noCache,
    );
    expect(env.values, {nvidiaAotModelPathVariable: '/models/gemma.litertlm'});
    expect(warnings.single, contains(file.path));
  });
}
