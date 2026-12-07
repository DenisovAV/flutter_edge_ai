// NVIDIA's engine caches under the engine's cacheDir: the three variables
// LiteRT-LM's SetDefaultNvidiaCacheLocations would otherwise point next to
// the model file, set for the process before an NVIDIA NPU create, owned
// process-wide through a marker variable.
import 'dart:convert';
import 'dart:io';

import 'package:litertlm_dart/src/ffi/nvidia_cache_env.dart';
import 'package:test/test.dart';

/// A process environment in a map; [failing] names refuse to be set.
final class _Env implements NvidiaProcessEnvironment {
  _Env([Map<String, String>? initial, this.failing = const {}])
    : values = {...?initial};

  final Map<String, String> values;
  final Set<String> failing;

  @override
  String? operator [](String name) => values[name];

  @override
  String? set(String name, String value) {
    if (failing.contains(name)) return 'setenv($name) failed';
    values[name] = value;
    return null;
  }

  @override
  String? remove(String name) {
    values.remove(name);
    return null;
  }

  /// The three cache variables only.
  Map<String, String> get cache => {
    for (final n in nvidiaCacheVariables) n: ?values[n],
  };
}

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('nvidia_cache_'));
  tearDown(() => root.deleteSync(recursive: true));

  NvidiaCacheOutcome apply(
    _Env env, {
    String os = 'linux',
    String? cacheDir = '',
    String model = '/models/gemma.litertlm',
    String Function(String)? shortPath,
    List<String>? warnings,
  }) => setNvidiaCacheLocationsIn(
    env,
    modelPath: model,
    cacheDir: cacheDir == '' ? root.path : cacheDir,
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
    expect(env.cache, {
      nvidiaAotModelPathVariable: '/models/gemma.litertlm',
      nvidiaAotCacheDirVariable: aot,
      nvidiaRuntimeCacheDirVariable: runtime,
    });
    expect(Directory(aot).existsSync(), isTrue);
    expect(Directory(runtime).existsSync(), isTrue);
  });

  test("the app's own values are kept, any of the five names, and said in "
      'release once', () {
    for (final name in [
      ...nvidiaCacheVariables,
      ...nvidiaOlderCacheVariables,
    ]) {
      final env = _Env({name: '/app/chosen'});
      final warnings = <String>[];
      expect(
        apply(env, warnings: warnings),
        NvidiaCacheOutcome.keptEnvironment,
        reason: name,
      );
      expect(env.cache, {
        if (nvidiaCacheVariables.contains(name)) name: '/app/chosen',
      }, reason: name);
      expect(warnings.single, contains(name), reason: name);
      apply(env, warnings: warnings);
      expect(warnings, hasLength(1), reason: 'said once: $name');
    }
  });

  test('ownership is process-wide: values another isolate of this package '
      "set (the marker) are replaced, not kept as the app's", () {
    final env = _Env();
    apply(env, model: '/models/a.litertlm');
    // Another isolate: nothing of this one's state, only the environment.
    final other = _Env(env.values);
    final dir = Directory('${root.path}/other')..createSync();
    expect(
      apply(other, model: '/models/b.litertlm', cacheDir: dir.path),
      NvidiaCacheOutcome.set,
    );
    expect(other[nvidiaAotModelPathVariable], '/models/b.litertlm');
    expect(other[nvidiaAotCacheDirVariable], '${dir.path}/nvidia/tensorrt_aot');
  });

  test("LiteRT-LM's own defaults from an earlier cache-less load are not the "
      "app's: replaced", () {
    final env = _Env({
      nvidiaAotModelPathVariable: '/models/a/a.litertlm',
      nvidiaAotCacheDirVariable: '/models/a/litert_nvidia_tensorrt_aot_cache',
      nvidiaRuntimeCacheDirVariable:
          '/models/a/litert_nvidia_dispatch_runtime_cache',
    });
    expect(apply(env, model: '/models/b.litertlm'), NvidiaCacheOutcome.set);
    expect(env[nvidiaAotModelPathVariable], '/models/b.litertlm');
    expect(env[nvidiaAotCacheDirVariable], '${root.path}/nvidia/tensorrt_aot');
  });

  test('a load without a cacheDir removes what this package set, so '
      "LiteRT-LM's default applies; nothing else is touched", () {
    final env = _Env({'UNRELATED': 'x'});
    apply(env);
    expect(apply(env, cacheDir: null), NvidiaCacheOutcome.leftToLiteRtLm);
    expect(env.cache, isEmpty);
    expect(env.values, {'UNRELATED': 'x'});
  });

  test('a fallback removes the cache folders this package set before and '
      'keeps the new model path', () {
    final env = _Env();
    apply(env, model: '/models/a.litertlm');
    final file = File('${root.path}/not-a-dir')..writeAsStringSync('x');
    final warnings = <String>[];
    expect(
      apply(
        env,
        model: '/models/b.litertlm',
        cacheDir: file.path,
        warnings: warnings,
      ),
      NvidiaCacheOutcome.noCache,
    );
    expect(env.cache, {nvidiaAotModelPathVariable: '/models/b.litertlm'});
    expect(warnings.single, contains(file.path));
  });

  test("windows: model A's path is never left for model B: B with no ASCII "
      'form removes it (LiteRT-LM then skips its own fallback)', () {
    final env = _Env();
    apply(env, os: 'windows', model: r'C:\models\a.litertlm');
    final wide = Directory('${root.path}/Сергей')..createSync();
    final warnings = <String>[];
    expect(
      apply(
        env,
        os: 'windows',
        cacheDir: wide.path,
        model: r'C:\Сергей\b.litertlm',
        warnings: warnings,
      ),
      NvidiaCacheOutcome.noCache,
    );
    expect(env.cache, isEmpty);
    expect(warnings.single, contains('rebuilt at every load'));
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
    for (final v in env.cache.values) {
      expect(v.codeUnits.every((c) => c < 0x80), isTrue, reason: v);
    }
  });

  test('windows: a cacheDir with no ASCII form keeps no engine cache, says '
      'so in release, and still names the model', () {
    final env = _Env();
    final warnings = <String>[];
    final wide = Directory('${root.path}/Сергей')..createSync();
    expect(
      apply(
        env,
        os: 'windows',
        cacheDir: wide.path,
        model: r'C:\models\m.litertlm',
        warnings: warnings,
      ),
      NvidiaCacheOutcome.noCache,
    );
    expect(env.cache, {nvidiaAotModelPathVariable: r'C:\models\m.litertlm'});
    expect(warnings.single, contains('rebuilt at every load'));
  });

  test('a variable that cannot be set is a warning naming it, never a '
      'throw; only what was set is owned', () {
    final env = _Env(null, {nvidiaRuntimeCacheDirVariable});
    final warnings = <String>[];
    expect(apply(env, warnings: warnings), NvidiaCacheOutcome.set);
    expect(warnings.single, contains(nvidiaRuntimeCacheDirVariable));
    expect(env.cache.keys, isNot(contains(nvidiaRuntimeCacheDirVariable)));
    expect((jsonDecode(env[nvidiaCacheOwnerVariable]!) as Map).keys, {
      nvidiaAotModelPathVariable,
      nvidiaAotCacheDirVariable,
    });
    // A later load, the variable now settable: the other two are still ours.
    final ok = _Env(env.values);
    final dir = Directory('${root.path}/next')..createSync();
    expect(apply(ok, cacheDir: dir.path), NvidiaCacheOutcome.set);
    expect(ok[nvidiaAotCacheDirVariable], '${dir.path}/nvidia/tensorrt_aot');
  });
}
