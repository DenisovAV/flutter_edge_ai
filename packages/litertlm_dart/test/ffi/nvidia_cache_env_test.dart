// The three variables that say where NVIDIA TensorRT-RTX keeps its engine
// caches, set for the process before an NVIDIA NPU create.
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:litertlm_dart/src/ffi/nvidia_cache_env.dart';
import 'package:test/test.dart';

/// A process environment in a map; [failing] names refuse a value.
final class _Env implements NvidiaProcessEnvironment {
  _Env([Map<String, String>? initial, this.failing = const {}])
    : values = {...?initial};

  final Map<String, String> values;
  final Set<String> failing;

  /// What LiteRT-LM recorded as its own defaults.
  final recorded = <String, String>{};

  @override
  String? operator [](String name) => values[name];

  @override
  String? write(String name, String? value) {
    if (failing.contains(name) && value != null) return 'setenv($name) failed';
    value == null ? values.remove(name) : values[name] = value;
    return null;
  }

  /// The three cache variables only.
  Map<String, String> get cache => {
    for (final n in nvidiaCacheVariables) n: ?values[n],
  };

  /// LiteRT-LM's SetDefaultNvidiaCacheLocations, run by every NVIDIA create:
  /// takes out its own earlier values that still hold, then, when the
  /// environment names no location, sets the three beside the model.
  void upstreamCreate(String model) {
    recorded.forEach((name, value) {
      if (values[name] == value) values.remove(name);
    });
    recorded.clear();
    if ([
      ...nvidiaCacheVariables,
      ...nvidiaOlderCacheVariables,
    ].any(values.containsKey)) {
      return;
    }
    final dir = File(model).parent.path;
    recorded.addAll({
      nvidiaAotModelPathVariable: model,
      nvidiaAotCacheDirVariable: '$dir/litert_nvidia_tensorrt_aot_cache',
      nvidiaRuntimeCacheDirVariable:
          '$dir/litert_nvidia_dispatch_runtime_cache',
    });
    values.addAll(recorded);
  }
}

void main() {
  late Directory root;
  late String model;
  late String cacheDir;
  setUp(() {
    root = Directory.systemTemp.createTempSync('nvidia_cache_');
    Directory('${root.path}/models').createSync();
    model = '${root.path}/models/gemma.litertlm';
    cacheDir = '${root.path}/cache';
  });
  tearDown(() => root.deleteSync(recursive: true));

  /// A load: this package's part, then LiteRT-LM's, which a create that
  /// fails early ([created] false) never reaches.
  void load(
    _Env env, {
    required String? cacheDir,
    String? path,
    String os = 'linux',
    String Function(String)? shortPath,
    List<String>? warnings,
    bool created = true,
  }) {
    setNvidiaCacheLocationsIn(
      env,
      modelPath: path ?? model,
      cacheDir: cacheDir,
      operatingSystem: os,
      shortPath: shortPath ?? (p) => p,
      warn: (m) => warnings?.add(m),
      log: (_) {},
    );
    if (created && os != 'windows') env.upstreamCreate(path ?? model);
  }

  Map<String, String> under(String dir, {String? path}) => {
    nvidiaAotModelPathVariable: path ?? model,
    nvidiaAotCacheDirVariable: '$dir/nvidia/tensorrt_aot',
    nvidiaRuntimeCacheDirVariable: '$dir/nvidia/dispatch_runtime',
  };

  test('both caches under cacheDir/nvidia, created; the model path names the '
      'engine', () {
    final env = _Env();
    load(env, cacheDir: cacheDir);
    expect(env.cache, under(cacheDir));
    expect(Directory('$cacheDir/nvidia/tensorrt_aot').existsSync(), isTrue);
    expect(Directory('$cacheDir/nvidia/dispatch_runtime').existsSync(), isTrue);
  });

  test("a load without a cacheDir keeps LiteRT-LM's default, the model's "
      'folder', () {
    final env = _Env();
    load(env, cacheDir: cacheDir);
    load(env, cacheDir: null);
    expect(env.cache, {
      nvidiaAotModelPathVariable: model,
      nvidiaAotCacheDirVariable:
          '${root.path}/models/litert_nvidia_tensorrt_aot_cache',
      nvidiaRuntimeCacheDirVariable:
          '${root.path}/models/litert_nvidia_dispatch_runtime_cache',
    });
  });

  for (final (name, none) in [
    ('":nocache"', ':nocache'),
    ('":memory"', ':memory'),
    ('a cacheDir that cannot be created', null),
  ]) {
    test('after a load without a cacheDir, $name keeps no cache and the next '
        'cacheDir is honoured', () {
      final env = _Env();
      load(env, cacheDir: null);
      final file = File('${root.path}/file')..writeAsStringSync('x');
      final warnings = <String>[];
      load(env, cacheDir: none ?? file.path, warnings: warnings);
      expect(env.cache, {nvidiaAotModelPathVariable: model});
      expect(warnings, none == null ? [contains(file.path)] : isEmpty);
      expect(Directory(':nocache').existsSync(), isFalse);
      expect(Directory(':memory').existsSync(), isFalse);

      warnings.clear();
      load(env, cacheDir: cacheDir, warnings: warnings);
      expect(env.cache, under(cacheDir));
      expect(warnings, isEmpty);
    });
  }

  test('a ":nocache" load whose create failed leaves nothing that makes the '
      'next cacheDir ignored', () {
    final env = _Env();
    load(env, cacheDir: null);
    load(env, cacheDir: ':nocache', created: false);
    expect(env.cache, {nvidiaAotModelPathVariable: model});
    load(env, cacheDir: cacheDir);
    expect(env.cache, under(cacheDir));
  });

  test('the same model loaded without a cacheDir and then with one keeps its '
      "model path through LiteRT-LM's own clean-up", () {
    final env = _Env();
    load(env, cacheDir: null);
    load(env, cacheDir: cacheDir);
    expect(env.cache, under(cacheDir));
  });

  test('a cacheDir that exists but cannot be written to keeps no cache', () {
    final env = _Env();
    load(env, cacheDir: cacheDir);
    for (final dir in ['tensorrt_aot', 'dispatch_runtime']) {
      Process.runSync('chmod', ['500', '$cacheDir/nvidia/$dir']);
    }
    final warnings = <String>[];
    load(env, cacheDir: cacheDir, warnings: warnings);
    for (final dir in ['tensorrt_aot', 'dispatch_runtime']) {
      Process.runSync('chmod', ['700', '$cacheDir/nvidia/$dir']);
    }
    expect(env.cache, {nvidiaAotModelPathVariable: model});
    expect(warnings.single, contains(cacheDir));
  }, testOn: '!windows');

  test("the app's own values are kept, any of the five names, and said once "
      'per process', () {
    for (final name in [
      ...nvidiaCacheVariables,
      ...nvidiaOlderCacheVariables,
    ]) {
      final env = _Env({name: '/app/chosen'});
      final warnings = <String>[];
      load(env, cacheDir: cacheDir, warnings: warnings);
      load(env, cacheDir: null, warnings: warnings);
      expect(env.cache, {
        if (nvidiaCacheVariables.contains(name)) name: '/app/chosen',
      }, reason: name);
      expect(env[name], '/app/chosen');
      expect(warnings.single, contains(name), reason: name);
    }
  });

  test("another isolate replaces this package's values: the environment says "
      'whose they are', () {
    final env = _Env();
    load(env, cacheDir: cacheDir);
    final other = _Env(env.values);
    load(other, cacheDir: '${root.path}/other', path: '$model.b');
    expect(other.cache, under('${root.path}/other', path: '$model.b'));
  });

  test('a variable that cannot be set is a warning naming it, never a throw; '
      'the next load sets it', () {
    final env = _Env(null, {nvidiaRuntimeCacheDirVariable});
    final warnings = <String>[];
    load(env, cacheDir: cacheDir, warnings: warnings);
    expect(warnings.single, contains(nvidiaRuntimeCacheDirVariable));
    final ok = _Env(env.values);
    load(ok, cacheDir: '${root.path}/next');
    expect(ok.cache, under('${root.path}/next'));
  });

  test('a marker of whose the values are that cannot be set is a warning: the '
      "next load takes them for the app's", () {
    const marker = 'LITERTLM_DART_NVIDIA_CACHE_OWNER';
    final warnings = <String>[];
    load(_Env(null, {marker}), cacheDir: cacheDir, warnings: warnings);
    expect(warnings.single, contains(marker));
  });

  group('windows', () {
    test('a path outside ASCII goes as its 8.3 short form', () {
      final env = _Env();
      load(
        env,
        os: 'windows',
        cacheDir: '${root.path}/José',
        path: r'C:\Users\José\m.litertlm',
        shortPath: (p) => p.replaceAll('José', 'D0AB~1'),
      );
      expect(env.cache, hasLength(3));
      for (final v in env.cache.values) {
        expect(v.codeUnits.every((c) => c < 0x80), isTrue, reason: v);
      }
    });

    test('a cacheDir with no ASCII form keeps no cache, says so, and still '
        'names the model', () {
      final env = _Env();
      final warnings = <String>[];
      load(
        env,
        os: 'windows',
        cacheDir: '${root.path}/José',
        path: r'C:\models\m.litertlm',
        warnings: warnings,
      );
      expect(env.cache, {nvidiaAotModelPathVariable: r'C:\models\m.litertlm'});
      expect(warnings.single, contains('rebuilt at every load'));
    });

    test("a model path with no ASCII form leaves nothing of the earlier "
        "model's: LiteRT-LM then keeps no cache itself", () {
      final env = _Env();
      load(env, os: 'windows', cacheDir: cacheDir, path: r'C:\models\a');
      final warnings = <String>[];
      void loadB(String dir) => load(
        env,
        os: 'windows',
        cacheDir: dir,
        path: r'C:\José\b',
        warnings: warnings,
      );
      loadB(cacheDir);
      expect(env.cache, isEmpty);
      expect(
        warnings.single,
        allOf(contains(r'C:\José\b'), contains('rebuilt at every load')),
      );
      warnings.clear();
      loadB(':nocache');
      expect(warnings, isEmpty, reason: 'no cache was asked for');
    });
  });

  test("libc's environment is written and cleared", () {
    final getenv = DynamicLibrary.process()
        .lookupFunction<
          Pointer<Utf8> Function(Pointer<Utf8>),
          Pointer<Utf8> Function(Pointer<Utf8>)
        >('getenv');
    Map<String, String> read() => using(
      (arena) => {
        for (final name in nvidiaCacheVariables)
          if (getenv(name.toNativeUtf8(allocator: arena)) case final value
              when value != nullptr)
            name: value.toDartString(),
      },
    );
    setNvidiaCacheLocations(modelPath: model, cacheDir: cacheDir);
    expect(read(), under(cacheDir));
    setNvidiaCacheLocations(modelPath: model, cacheDir: ':nocache');
    expect(read(), {nvidiaAotModelPathVariable: model});
  }, testOn: '!windows');
}
