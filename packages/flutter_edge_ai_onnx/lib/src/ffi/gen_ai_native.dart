// The native side every ORT-GenAI worker shares: opening the libraries
// (with the `ORT_LIB_PATH` co-location fix), a model created on chosen
// execution providers, its device type, and the check of an `OgaResult`.
// Used by the generation worker (`gen_ai_client.dart`) and the
// speech-to-text worker (`gen_ai_stt_ffi.dart`); src-only.

import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:ffi/ffi.dart' as pkg_ffi;
import 'package:flutter_edge_ai/engine.dart' show edgeAiLog;

import 'ort_genai_bindings.g.dart';
import 'ort_telemetry.dart';

/// Throws a [StateError] naming [step] and ORT-GenAI's message when [result]
/// is an error; frees it either way.
void checkGenAi(
  OrtGenAiBindings oga,
  ffi.Pointer<OgaResult> result,
  String step,
) {
  if (result == ffi.nullptr) return;
  // Free the result in `finally`, so a non-UTF-8 error message
  // (toDartString() throwing) cannot leak the native OgaResult handle.
  try {
    final errPtr = oga.OgaResultGetError(result);
    final message = errPtr == ffi.nullptr
        ? '<no message>'
        : errPtr.cast<pkg_ffi.Utf8>().toDartString();
    throw StateError('ORT-GenAI $step failed: $message');
  } finally {
    oga.OgaDestroyResult(result);
  }
}

/// Candidate paths/names to try opening [libraryName] (bare, no `lib`
/// prefix/extension) with, in priority order, for the current platform.
///
/// On macOS the FIRST candidate is the CodeAsset's framework leaf name
/// (`hook/build.dart` registers each dylib under a bare asset name; Flutter's
/// macOS build wraps every CodeAsset in its own `<name>.framework`, renaming
/// the binary inside to `<name>.framework/<name>`) — Task 4's framework-wrap
/// risk: GenAI dlopens `libonnxruntime.dylib` by BARE LEAF NAME at runtime,
/// which does not automatically resolve to an already-loaded framework-wrapped
/// image unless something opens it by its real (framework) path FIRST, putting
/// it in dyld's loaded-image set before GenAI's own lookup runs. The bare
/// `lib<name>.dylib` names are a fallback for host runs that bypass the
/// CodeAsset bundle (`flutter test`, the macOS host smoke test's `libsDir`
/// override takes priority over all of this — see [openGenAiLibraries]).
///
/// iOS gets its OWN branch, deliberately NOT grouped with macOS: iOS dyld 4
/// cannot resolve a bare `<name>.framework/<name>` leaf name the way macOS's
/// dyld does — it needs an explicit anchor, exactly the
/// `@executable_path/Frameworks/<name>.framework/<name>` shape
/// `litertlm_dart/lib/src/ffi/litert_lm_client.dart` already uses
/// (and documents, with the same "dyld 4 cannot resolve from .framework
/// names alone" reasoning) for `LiteRtLm.framework`/`StreamProxy.framework`.
/// A bare leaf name here would dlopen-fail on every real iPhone (and the
/// simulator — verified: unanchored fails there too). This list is only ever
/// consulted for `'onnxruntime-genai'` on iOS — genai links its own ORT
/// statically (see [openGenAiLibraries]'s iOS branch), so the generation
/// client never opens `'onnxruntime'` there; the bundled
/// `onnxruntime.framework` is the embedding client's.
List<String> _candidateNames(String libraryName) {
  if (Platform.isIOS) {
    return [
      '@executable_path/Frameworks/$libraryName.framework/$libraryName',
      'lib$libraryName.dylib',
    ];
  }
  if (Platform.isMacOS) {
    return ['$libraryName.framework/$libraryName', 'lib$libraryName.dylib'];
  }
  if (Platform.isLinux || Platform.isAndroid) return ['lib$libraryName.so'];
  if (Platform.isWindows) return ['$libraryName.dll'];
  throw UnsupportedError(
    'ONNX GenAI is not available on ${Platform.operatingSystem}',
  );
}

ffi.DynamicLibrary _openFirst(List<String> candidates) {
  Object? lastError;
  for (final path in candidates) {
    try {
      return ffi.DynamicLibrary.open(path);
    } catch (e) {
      lastError = e;
    }
  }
  throw StateError('Could not open any of $candidates. Last error: $lastError');
}

/// POSIX `Dl_info` — only `dli_fname` (the absolute on-disk path of the image
/// a symbol lives in) is used here.
final class _DlInfo extends ffi.Struct {
  external ffi.Pointer<pkg_ffi.Utf8> dli_fname;
  external ffi.Pointer<ffi.Void> dli_fbase;
  external ffi.Pointer<pkg_ffi.Utf8> dli_sname;
  external ffi.Pointer<ffi.Void> dli_saddr;
}

typedef _DladdrNative =
    ffi.Int32 Function(ffi.Pointer<ffi.Void>, ffi.Pointer<_DlInfo>);
typedef _DladdrDart = int Function(ffi.Pointer<ffi.Void>, ffi.Pointer<_DlInfo>);
typedef _SetenvNative =
    ffi.Int32 Function(
      ffi.Pointer<pkg_ffi.Utf8>,
      ffi.Pointer<pkg_ffi.Utf8>,
      ffi.Int32,
    );
typedef _SetenvDart =
    int Function(ffi.Pointer<pkg_ffi.Utf8>, ffi.Pointer<pkg_ffi.Utf8>, int);

/// Resolves the absolute on-disk path of the already-loaded [ortLib] via
/// `dladdr` on its `OrtGetApiBase` symbol, then exports it as `ORT_LIB_PATH`.
///
/// This is the fix for the framework-wrap co-location blocker: onnxruntime-genai
/// resolves onnxruntime at runtime by a bare `dlopen("libonnxruntime.dylib")`
/// (a string constant, not a Mach-O load command — nothing for install_name_tool
/// to patch) with a `dladdr`-based "next to my own binary" fallback. Under
/// Flutter's Native-Assets `.framework` wrapping the two libs land in SEPARATE
/// `.framework` bundles, so that fallback fails. But GenAI's `InitApi()` checks
/// the `ORT_LIB_PATH` env var FIRST and unconditionally `dlopen`s that absolute
/// path — Microsoft's own sanctioned override. We set it before GenAI's dylib
/// static initializer runs (i.e. before opening its library), pointing at ORT's
/// real path (whatever Flutter named the framework), so resolution succeeds with
/// zero packaging/Podfile/hook changes. No-op on platforms without
/// dladdr/setenv. iOS keeps the `Platform.isIOS` gate below (this function IS
/// harmless there — genai's iOS build is static, so `ORT_LIB_PATH` is simply
/// never consulted) but [openGenAiLibraries]'s iOS branch never calls this
/// function at all — see its doc for why an explicit skip is cleaner than
/// relying on this being a no-op.
void _exportOrtLibPath(ffi.DynamicLibrary ortLib) {
  if (!(Platform.isMacOS || Platform.isIOS || Platform.isLinux)) return;
  final proc = ffi.DynamicLibrary.process();
  final dladdr = proc.lookupFunction<_DladdrNative, _DladdrDart>('dladdr');
  final setenv = proc.lookupFunction<_SetenvNative, _SetenvDart>('setenv');
  final info = pkg_ffi.calloc<_DlInfo>();
  final namePtr = 'ORT_LIB_PATH'.toNativeUtf8();
  ffi.Pointer<pkg_ffi.Utf8>? valuePtr;
  try {
    final sym = ortLib.lookup<ffi.Void>('OrtGetApiBase');
    if (dladdr(sym, info) == 0 || info.ref.dli_fname == ffi.nullptr) return;
    final ortPath = info.ref.dli_fname.toDartString();
    valuePtr = ortPath.toNativeUtf8();
    setenv(namePtr, valuePtr, 1); // overwrite
    edgeAiLog('[OnnxGenAi] ORT_LIB_PATH=$ortPath');
  } catch (_) {
    // Best-effort: if the env override can't be set, GenAI still tries its
    // bare-name + self-directory paths (works for the flat host-test layout).
  } finally {
    pkg_ffi.calloc.free(info);
    pkg_ffi.calloc.free(namePtr);
    if (valuePtr != null) pkg_ffi.calloc.free(valuePtr);
  }
}

(ffi.DynamicLibrary, ffi.DynamicLibrary) openGenAiLibraries(String? libsDir) {
  disableOrtTelemetry();
  if (Platform.isIOS && libsDir == null) {
    // On iOS onnxruntime-genai statically links its own ORT — verified via
    // `otool -L` (zero LC_LOAD_DYLIB on onnxruntime) on the extracted
    // xcframework slice; since 0.18.0 that ORT is private (only `Oga*` is
    // exported). The `onnxruntime.framework` the hook also bundles on iOS is
    // the embedding arm's, not genai's; see this file's top doc. Skip the
    // two-library open/`ORT_LIB_PATH` dance entirely: genai does no runtime
    // dlopen of ORT on iOS (a static build, unlike macOS's
    // `MACOS_USE_DLOPEN` path), so there is nothing to co-locate — calling
    // `_exportOrtLibPath` here would be a harmless no-op (its own
    // `Platform.isIOS` gate stays for that reason) but an explicit skip is
    // cleaner than relying on it.
    final genaiLib = _openFirst(_candidateNames('onnxruntime-genai'));
    return (genaiLib, genaiLib);
  }

  final ffi.DynamicLibrary ortLib;
  if (libsDir != null) {
    // Host-test override (FLUTTER_GEMMA_ORT_GENAI_LIBS / the macOS host
    // smoke test): exact spike layout, bare platform-default names in one
    // directory — bypasses the CodeAsset bundle entirely.
    final ortName = _candidateNames('onnxruntime').last;
    ortLib = ffi.DynamicLibrary.open('$libsDir/$ortName');
  } else {
    ortLib = _openFirst(_candidateNames('onnxruntime'));
  }
  ortLib.providesSymbol('OrtGetApiBase'); // keep ortLib reachable/loaded

  // Point GenAI's InitApi() at ORT's real absolute path BEFORE its dylib static
  // initializer (which resolves ORT) runs — i.e. before we open the GenAI lib.
  _exportOrtLibPath(ortLib);

  final genaiLib = libsDir != null
      ? ffi.DynamicLibrary.open(
          '$libsDir/${_candidateNames('onnxruntime-genai').last}',
        )
      : _openFirst(_candidateNames('onnxruntime-genai'));
  return (ortLib, genaiLib);
}

/// Creates the model with exactly [providers] as its execution providers,
/// in order — none = ONNX Runtime's CPU provider — in place of the ones
/// its `genai_config.json` names.
void createGenAiModelOn(
  OrtGenAiBindings oga,
  ffi.Pointer<pkg_ffi.Utf8> configPathC,
  List<String> providers,
  ffi.Pointer<ffi.Pointer<OgaModel>> modelOut,
) {
  final configOut = pkg_ffi.calloc<ffi.Pointer<OgaConfig>>();
  ffi.Pointer<OgaConfig>? config;
  try {
    checkGenAi(
      oga,
      oga.OgaCreateConfig(configPathC.cast(), configOut),
      'OgaCreateConfig',
    );
    config = configOut.value;
    checkGenAi(
      oga,
      oga.OgaConfigClearProviders(config),
      'OgaConfigClearProviders',
    );
    for (final provider in providers) {
      final providerC = provider.toNativeUtf8();
      try {
        checkGenAi(
          oga,
          oga.OgaConfigAppendProvider(config, providerC.cast()),
          'OgaConfigAppendProvider($provider)',
        );
      } finally {
        pkg_ffi.calloc.free(providerC);
      }
    }
    checkGenAi(
      oga,
      oga.OgaCreateModelFromConfig(config, modelOut),
      'OgaCreateModelFromConfig'
      '(${providers.isEmpty ? "CPU" : providers.join(", ")})',
    );
  } finally {
    if (config != null) oga.OgaDestroyConfig(config);
    pkg_ffi.calloc.free(configOut);
  }
}

/// [model]'s device type (`OgaModelGetDeviceType`); null, printed, when
/// the runtime cannot say — `activeBackend` is then null, never a guess.
String? readGenAiDeviceType(
  OrtGenAiBindings oga,
  ffi.Pointer<OgaModel> model, {
  required String consequence,
}) {
  final out = pkg_ffi.calloc<ffi.Pointer<ffi.Char>>();
  try {
    checkGenAi(
      oga,
      oga.OgaModelGetDeviceType(model, out),
      'OgaModelGetDeviceType',
    );
    final value = out.value;
    if (value == ffi.nullptr) return null;
    try {
      return value.cast<pkg_ffi.Utf8>().toDartString();
    } finally {
      oga.OgaDestroyString(value);
    }
  } on Object catch (e) {
    // A library without the export throws from the symbol lookup. Printed,
    // not logged: release builds would otherwise show a null activeBackend
    // with no reason.
    // ignore: avoid_print
    print(
      '[flutter_edge_ai] WARNING: ONNX ORT-GenAI could not report the '
      "model's device type: $consequence: $e",
    );
    return null;
  } finally {
    pkg_ffi.calloc.free(out);
  }
}
