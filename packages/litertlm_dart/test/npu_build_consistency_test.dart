// The build side of each NPU vendor ([NpuStack]) agrees with the table: the
// places the compiler cannot reach — the release gate that every native
// tarball passes and the core plugin's AndroidManifest.xml — name what the
// table says. A vendor added to the table without them fails here instead of
// shipping a dispatch no tarball carries or a probe whose dlopen the app's
// linker namespace refuses.

import 'dart:io';

import 'package:litertlm_dart/src/ffi/npu_stack_manifest.dart';
import 'package:litertlm_dart/src/hook/nvidia_runtime.dart';
import 'package:litertlm_dart/src/runtime/npu_stacks.dart';
import 'package:test/test.dart';

/// `[array]=( … )` (REQUIRED or FORBIDDEN) of verify_tarball_manifest.sh, as
/// `<tarball>:<path>`.
Set<String> _tarballRules(String array) {
  final script = File(
    'native/litert_lm/verify_tarball_manifest.sh',
  ).readAsStringSync().replaceAll('\r\n', '\n');
  final block = RegExp(
    '^$array=\\(\n(.*?)^\\)',
    multiLine: true,
    dotAll: true,
  ).firstMatch(script);
  expect(block, isNotNull, reason: '$array=( … ) not found');
  return {
    for (final line in block!.group(1)!.split('\n'))
      if (RegExp(r'^\s*"([^"]+)"').firstMatch(line) case final m?) m.group(1)!,
  };
}

/// The native tarball of [abi]: its `<os>_<arch>` with x64 spelled x86_64, as
/// the hook's `_prebuiltDirName` names it.
String _tarballOf(String abi) => abi.replaceFirst(RegExp(r'_x64$'), '_x86_64');

String _osOf(String abi) => abi.split('_').first;

/// [name] as a file on [os].
String _fileOf(String name, String os) => switch (os) {
  'windows' => '$name.dll',
  'macos' => 'lib$name.dylib',
  _ => 'lib$name.so',
};

/// A workflow file with CRLF folded: a Windows checkout may carry either.
String _workflow(String name) => File(
  '../../.github/workflows/$name',
).readAsStringSync().replaceAll('\r\n', '\n');

/// `$ovWanted = @( … )` of a Windows native workflow: the OpenVINO DLLs CI
/// copies into the tarball (TBB is matched by wildcard there, not listed).
Set<String> _ovWanted(String workflow) {
  // Up to the line that is only `)`: the comments inside the list hold
  // parentheses of their own.
  final block = RegExp(
    r'\$ovWanted = @\(\n(.*?)^\s*\)\s*$',
    multiLine: true,
    dotAll: true,
  ).firstMatch(_workflow(workflow));
  expect(block, isNotNull, reason: '\$ovWanted not found in $workflow');
  return {
    for (final line in block!.group(1)!.split('\n'))
      if (RegExp(r"^\s*'([^']+)'").firstMatch(line) case final m?) m.group(1)!,
  };
}

/// The names of `$ovSha256 = @{ … }`: every OpenVINO and TBB DLL the workflow
/// stages, exactly, each with its pinned sha256.
Set<String> _ovPinned(String workflow) {
  final block = RegExp(
    r'\$ovSha256 = @\{\n(.*?)^\s*\}\s*$',
    multiLine: true,
    dotAll: true,
  ).firstMatch(_workflow(workflow));
  expect(block, isNotNull, reason: '\$ovSha256 not found in $workflow');
  return {
    for (final line in block!.group(1)!.split('\n'))
      if (RegExp(r"^\s*'([^']+)' = '[0-9a-f]{64}'$").firstMatch(line)
          case final m?)
        m.group(1)!,
  };
}

const _windowsWorkflows = [
  'build-litertlm-native-windows.yml',
  'build-litertlm-native.yml',
];

void main() {
  test('a dispatch built from the pin is a required file of the tarball of '
      'each of its vendor\'s ABIs; one the hook fetches is forbidden there', () {
    final required = _tarballRules('REQUIRED');
    final forbidden = _tarballRules('FORBIDDEN');
    for (final vendor in NpuStack.values) {
      for (final abi in vendor.abis) {
        final entry =
            '${_tarballOf(abi)}:${_fileOf(npuDispatchLib(vendor), _osOf(abi))}';
        final inTarball = npuDispatchInNativeTarball(vendor);
        expect(
          required,
          inTarball ? contains(entry) : isNot(contains(entry)),
          reason: '${vendor.name} on $abi',
        );
        expect(
          forbidden,
          inTarball ? isNot(contains(entry)) : contains(entry),
          reason: '${vendor.name} on $abi',
        );
      }
    }
  });

  test("Google's MediaTek dispatch, which the hook fetches and stores behind "
      'our adapter, is forbidden in the Android tarball under that name', () {
    expect(
      _tarballRules('FORBIDDEN'),
      contains(
        '${_tarballOf('android_arm64')}:'
        '${_fileOf(mediatekLegacyDispatchLib, 'android')}',
      ),
    );
    expect(npuStackLibs(NpuStack.mediatek, 'android'), [
      mediatekDispatchLib,
      mediatekLegacyDispatchLib,
    ]);
  });

  test('every vendor\'s stack holds its dispatch, on each of its OSes', () {
    for (final vendor in NpuStack.values) {
      for (final os in {for (final abi in vendor.abis) _osOf(abi)}) {
        expect(
          npuStackLibs(vendor, os),
          contains(npuDispatchLib(vendor)),
          reason: '${vendor.name} on $os',
        );
      }
    }
  });

  test('every system library an Android vendor\'s stack or probe opens is '
      'declared in the core plugin manifest', () {
    final manifest = File(
      '../flutter_edge_ai/android/src/main/AndroidManifest.xml',
    ).readAsStringSync().replaceAll('\r\n', '\n');
    final declared = {
      for (final m in RegExp(
        r'<uses-native-library\s+android:name="([^"]+)"',
      ).allMatches(manifest))
        m.group(1)!,
    };
    for (final vendor in NpuStack.values) {
      final onAndroid = vendor.abis.any((abi) => _osOf(abi) == 'android');
      final libs = npuAndroidSystemLibs(vendor);
      if (!onAndroid) {
        expect(libs, isEmpty, reason: '${vendor.name} does not run on Android');
        continue;
      }
      expect(libs, isNotEmpty, reason: '${vendor.name} needs a device probe');
      expect(declared, containsAll(libs), reason: vendor.name);
    }
  });

  test('a vendor whose stack ships on request names its user_define in the '
      'refusal the runtime prints without it', () {
    // This test does not run the hook. That the hook's vendor loop reads
    // npuUserDefine(vendor) was measured 2026-10-18 on the example's APK:
    // 11 Qualcomm libraries with qualcomm_npu true, none with false.
    for (final vendor in NpuStack.values) {
      final define = npuUserDefine(vendor);
      final reason = npuNotBundledReason(vendor);
      if (define == null) {
        expect(reason, isNot(contains('user_defines')), reason: vendor.name);
      } else {
        expect(reason, contains('$define: true'), reason: vendor.name);
      }
    }
  });

  test('the Apple Core AI dispatch is a required file of the macOS arm64 '
      'tarball, and build_macos.sh builds it with one export', () {
    expect(
      _tarballRules('REQUIRED'),
      contains('macos_arm64:libLiteRtDispatch_AppleCoreAI.dylib'),
    );
    final script = File(
      'native/litert_lm/build_macos.sh',
    ).readAsStringSync().replaceAll('\r\n', '\n');
    expect(
      script,
      allOf(
        contains(
          "@litert//litert/vendors/apple_coreai/dispatch:"
          "libLiteRtDispatch_AppleCoreAI_dylib",
        ),
        contains('--repo_env=HERMETIC_PYTHON_VERSION='),
        contains('-exported_symbols_list'),
        contains('-headerpad_max_install_names'),
        contains('check_coreai_dispatch "\$PREBUILT_DIR"'),
      ),
    );
    expect(
      File(
        'native/litert_lm/apple_coreai_dispatch.exports',
      ).readAsLinesSync().where((l) => l.trim().isNotEmpty),
      ['_LiteRtDispatchQueryInterface'],
    );
  });

  test("NVIDIA's runtimes are forbidden in every native tarball and NVIDIA "
      "asset, under every name either OS gives them; LiteRT's NVIDIA "
      'libraries are required in their NVIDIA asset, forbidden in the base '
      'tarballs, and never under a name LiteRT scans for', () {
    final forbidden = _tarballRules('FORBIDDEN');
    final required = _tarballRules('REQUIRED');
    final hook = File('hook/build.dart').readAsStringSync();
    final tarballs = {
      for (final m in RegExp(r"'litertlm-(\w+)\.tar\.gz'").allMatches(hook))
        m.group(1)!,
    };
    expect(tarballs, hasLength(7));
    final assets = {
      for (final abi in NpuStack.nvidiaTensorRtRtx.abis)
        'nvidia-${_tarballOf(abi)}',
    };
    bool forbids(String tarball, String file) =>
        forbidden.where((r) => r.startsWith('$tarball:')).any((r) {
          final glob = r.substring(tarball.length + 1);
          return RegExp(
            '^${RegExp.escape(glob).replaceAll(r'\*', '.*')}\$',
          ).hasMatch(file);
        });
    for (final tarball in {...tarballs, ...assets}) {
      for (final os in ['linux', 'windows']) {
        for (final lib in [nvidiaTensorRtLib, nvidiaCudaRuntimeLib]) {
          final file = nvidiaRuntimeFileName(lib, os);
          expect(forbids(tarball, file), isTrue, reason: '$tarball:$file');
        }
      }
    }
    for (final abi in NpuStack.nvidiaTensorRtRtx.abis) {
      final tarball = _tarballOf(abi);
      final asset = 'nvidia-$tarball';
      final os = _osOf(abi);
      expect(
        nvidiaLiteRtArchives[abi]!.name,
        'litertlm-$asset.tar.gz',
        reason: abi,
      );
      for (final lib in [nvidiaDispatchLib, nvidiaCompilerPluginLib]) {
        final file = nvidiaRuntimeFileName(lib, os);
        expect(file, _fileOf(lib, os));
        expect(required, contains('$asset:$file'));
        expect(required, isNot(contains('$tarball:$file')));
        expect(forbids(asset, file), isFalse, reason: '$asset:$file');
        expect(forbids(tarball, file), isTrue, reason: '$tarball:$file');
        expect(nvidiaLiteRtArchives[abi]!.files.keys, contains(file));
      }
      expect(nvidiaLiteRtArchives[abi]!.files, hasLength(2));
      for (final name in [
        nvidiaStagedDispatchName,
        nvidiaStagedCompilerPluginName,
      ]) {
        for (final t in [tarball, asset]) {
          expect(
            forbidden.where((r) => r.startsWith('$t:') && r.contains(name)),
            isNotEmpty,
            reason: '$t:$name',
          );
        }
      }
    }
    expect(nvidiaLiteRtArchives.keys.toSet(), NpuStack.nvidiaTensorRtRtx.abis);
  });

  test("no list the hook bundles in every build names one of NVIDIA's "
      'libraries: they reach an app only through nvidia_npu', () {
    final hook = File('hook/build.dart').readAsStringSync();
    final bundle = hook.substring(
      hook.indexOf('final _litertlmBundle = _NativeBundle('),
      hook.indexOf('final _bundles = [_litertlmBundle];'),
    );
    final code = bundle
        .split('\n')
        .where((l) => !l.trimLeft().startsWith('//'))
        .join('\n');
    for (final lib in nvidiaNpuLibs) {
      expect(code, isNot(contains("'$lib'")), reason: lib);
    }
    expect(code, isNot(contains('nvidia')));
    for (final list in [intelNpuLibs, qualcommNpuLibs, qualcommNpuLibsLinux]) {
      expect(list.toSet().intersection(nvidiaNpuLibs.toSet()), isEmpty);
    }
  });

  test('the pinned NVIDIA runtime is complete per ABI of the stack: one '
      'TensorRT-RTX and one CUDA runtime, each member named as the dispatch '
      'imports it, each with its own wheel and licence', () {
    expect(nvidiaRuntimePins.keys.toSet(), NpuStack.nvidiaTensorRtRtx.abis);
    for (final abi in NpuStack.nvidiaTensorRtRtx.abis) {
      final os = _osOf(abi);
      final pins = nvidiaRuntimePins[abi]!;
      // Throws for a missing library or a member under another name.
      checkNvidiaRuntimePins(abi, pins);
      // The runtime libraries of the stack are exactly the pinned ones.
      expect(npuStackLibs(NpuStack.nvidiaTensorRtRtx, os).toSet(), {
        nvidiaDispatchLib,
        nvidiaCompilerPluginLib,
        ...pins.keys,
      }, reason: abi);
      for (final f in pins.values) {
        expect(f.wheelPath, startsWith('packages/'), reason: f.wheel);
        expect(f.wheelPath, endsWith('/${f.wheel}'), reason: f.wheel);
        expect(
          f.wheel,
          endsWith(os == 'windows' ? '_amd64.whl' : '_x86_64.whl'),
        );
        expect(f.wheelSha256, matches(RegExp(r'^[0-9a-f]{64}$')));
        expect(f.fileSha256, matches(RegExp(r'^[0-9a-f]{64}$')));
      }
      expect({for (final f in pins.values) f.wheel}, hasLength(pins.length));
    }
    expect(
      nvidiaWheelUrl(
        nvidiaRuntimePins['linux_x64']![nvidiaTensorRtLib]!,
        nvidiaDefaultPypiFilesBase,
      ).toString(),
      startsWith('https://files.pythonhosted.org/packages/'),
    );
  });

  test('the OpenVINO DLLs the Windows workflows put in the tarball are the '
      'ones intelNpuLibs bundles into the app', () {
    // One set in two places (npu_stacks.dart): a DLL only in $ovWanted reaches
    // the cache and never the app, as openvino_intel_npu_vm_runtime did.
    final bundled = {
      for (final lib in intelNpuLibs)
        if (lib != intelDispatchLib && !lib.startsWith('tbb')) '$lib.dll',
    };
    for (final workflow in _windowsWorkflows) {
      expect(_ovWanted(workflow), bundled, reason: workflow);
    }
  });

  test('the Windows workflows pin a sha256 for every OpenVINO and TBB DLL '
      'intelNpuLibs bundles, and no other', () {
    // TBB is staged by wildcard: a renamed one would reach the cache and
    // never the app, unless the pinned set names it.
    final bundled = {
      for (final lib in intelNpuLibs)
        if (lib != intelDispatchLib) '$lib.dll',
    };
    for (final workflow in _windowsWorkflows) {
      expect(_ovPinned(workflow), bundled, reason: workflow);
    }
  });

  test('the OpenVINO release the Windows workflows require is the one the '
      'LiteRT pin builds against', () {
    // The LiteRT pin names the OpenVINO build in
    // third_party/intel_openvino/openvino_version.bzl (OPENVINO_PEP440_VERSION
    // and the windows archive's build number): 2026.4.1-22982 at LiteRT-LM
    // v0.19.0 to v0.20.0, the 2026.5.0 pre-release (rc1) at v0.20.1 (LiteRT
    // 28e1e805, e824c17401): openvino_version.bzl names only
    // 2026.5.0.dev20261106; the build number 23816 is the one the windows
    // archive's runtime/version.txt carries (2026.5.0-23816-92096e1c255),
    // which is what the workflows compare; the 2026.5.0 release at the
    // LiteRT-LM 0.21 pins (LiteRT a5d835ce and 5d111371: openvino_version.bzl
    // names 2026.5.0.23836.73088206582, version.txt 2026.5.0-23836-73088206582-...).
    // Re-read both when the pin moves.
    const pinRelease = '2026.5.0-23836';
    for (final workflow in _windowsWorkflows) {
      expect(
        _workflow(workflow),
        contains("\$ovRelease = '$pinRelease'"),
        reason: workflow,
      );
    }
  });
}
