// Opening libLiteRtLm on Android so its exports land in the process-wide
// default symbol search scope, and checking that they did (#447).
//
// On Android the FIRST dlopen of a library decides whether its exports are
// reachable through `dlsym(RTLD_DEFAULT)`, and nothing afterwards changes it:
//
//   * Dart's `DynamicLibrary.open` passes RTLD_LAZY only, which bionic files as
//     RTLD_LOCAL;
//   * bionic's `dlsym(RTLD_DEFAULT)` walks only soinfos opened RTLD_GLOBAL;
//   * re-opening the same file with RTLD_GLOBAL returns the existing soinfo
//     with its flags untouched: bionic does not promote (glibc does).
//
// Measured on an API 36 arm64 emulator (`loader_order_447_test.dart` and
// `loader_order_fixed_447_test.dart` in the example's integration tests):
//
//   plain open first                      -> not visible
//   plain open, then RTLD_GLOBAL open     -> STILL not visible, handle non-NULL
//   RTLD_GLOBAL open, then plain open     -> visible
//
// The middle row is why this file verifies rather than trusts; the last row is
// why opening RTLD_GLOBAL first is enough.
//
// The shipped `stream_proxy.c` resolves nothing through `RTLD_DEFAULT`: the
// client passes it the chunk accessors of the library it drives, and nothing
// else in the shipped bundle is known to need the default scope (see the
// preload in litert_lm_client.dart). What the check still guarantees is that
// the LiteRT-LM symbols in the default scope, if any, are those of the library
// this package drives, not of another copy loaded first. It stays until a
// device run shows that a plain open is equivalent for the LLM, embedding and
// speech entry points. The error texts below still say the stream-callback ABI
// would be wrong: that was the consequence while the shim probed the default
// scope, and the texts are unchanged since.
//
// Both entry points do the raw `DynamicLibrary.open` themselves, so there is no
// way to open the library here without the preload.
//
// Android only: on glibc a later RTLD_GLOBAL dlopen promotes the object,
// Windows has no process-wide symbol namespace (`GetProcAddress` needs an
// HMODULE), and Apple's dlopen defaults to RTLD_GLOBAL.
//
// On Android LiteRT and LiteRT-LM are one shared object: `litert_bindings.dart`
// opens `libLiteRtLm.so` for the LiteRT C API there (a separate `libLiteRt.so`
// / `LiteRt.dll` on Linux and Windows), which is why the embeddings binding
// comes through here too.
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Every libLiteRtLm we ship exports this, so its absence means "this is not
/// our library", distinct from "our library is out of scope".
const _controlSymbol = 'litert_lm_engine_create';

/// The symbol whose ambient lookup is compared with a handle-scoped lookup of
/// the library we are about to drive.
const _probeSymbol = 'litert_lm_stream_chunk_get_text';

/// The address [name] resolves to through `dlsym(RTLD_DEFAULT)`, or null.
///
/// It answers for the namespace the preload went into: `libStreamProxy.so`,
/// whose `stream_proxy_load_global` does the RTLD_GLOBAL open, is dlopen'd by
/// the Dart VM itself, so bionic files it in the VM's linker namespace, and
/// `RTLD_DEFAULT` (which is caller-namespace-relative) walks the same global
/// group from both. Moving that open to `System.loadLibrary` or a split-APK
/// ClassLoader would make this lookup check a different namespace from the one
/// the preload changed.
int? _ambientAddress(String name) {
  final p = DynamicLibrary.process();
  return p.providesSymbol(name) ? p.lookup<Void>(name).address : null;
}

int? _handleAddress(DynamicLibrary lib, String name) =>
    lib.providesSymbol(name) ? lib.lookup<Void>(name).address : null;

typedef _LoadGlobalNative = Pointer<Void> Function(Pointer<Utf8>);
typedef _LoadGlobalDart = Pointer<Void> Function(Pointer<Utf8>);

/// Why the exports are, or are not, in the default search scope.
enum _Scope {
  /// The ambient lookup and our handle-scoped lookup agree. Both being absent
  /// counts too: no copy in the default scope exports the accessor, and the
  /// client refuses a library without it when it resolves the chunk
  /// accessors. So this means "agrees", not literally "is visible".
  agrees,

  /// The library is loaded and exports the control symbol, but only through a
  /// handle — something opened it locally first, by code outside this package.
  /// Permanent for the process: bionic does not promote.
  poisoned,

  /// The library loaded but does not export the control symbol at all, so this
  /// is not a load-order problem — the bundled artifact is not a libLiteRtLm
  /// this package can drive. Kept apart from [poisoned] because naming the
  /// wrong cause sends the reader hunting for a dlopen that does not exist.
  notExported,

  /// The ambient lookup and a handle-scoped lookup of the library we are about
  /// to drive disagree: a DIFFERENT copy of the LiteRT-LM symbols is in the
  /// default scope, and any ambient lookup of them binds to that copy while
  /// generation runs on ours.
  shadowed,

  /// libStreamProxy.so is not loadable, so the RTLD_GLOBAL preload could not
  /// be attempted at all. Its registration in `hook/build.dart` is conditional
  /// on the file being present in the native bundle, so a partial or stale
  /// cache can produce this.
  proxyUnavailable,
}

/// Loads [soname] with `RTLD_LAZY | RTLD_GLOBAL` via the shipped C helper and
/// reports whether its exports ended up in the default search scope.
///
/// Deliberately silent — each public entry point below phrases its own
/// message, because the same outcome means different things to them.
///
/// Throws when the library cannot be loaded at all, which is fatal for every
/// caller: whatever they wanted to do with it is not going to work.
_Scope _loadAndVerify(String soname, {required String proxyFailureContext}) {
  final _LoadGlobalDart loadGlobal;
  try {
    loadGlobal = DynamicLibrary.open('libStreamProxy.so')
        .lookupFunction<_LoadGlobalNative, _LoadGlobalDart>(
          'stream_proxy_load_global',
        );
  } on Object catch (e) {
    // Not fatal in itself for a handle-scoped caller, so report rather than
    // throw here and let the caller decide. Never silent: this is the one
    // failure that would otherwise look like "the preload ran and did nothing".
    _warn(
      'libStreamProxy.so could not be loaded ($e), so $soname was not '
      'preloaded into the default search scope. $proxyFailureContext This '
      'usually means a partial or stale native cache — `flutter clean` plus '
      'removing the litertlm_dart native cache directory rebuilds it.',
    );
    return _Scope.proxyUnavailable;
  }

  final pathPtr = soname.toNativeUtf8();
  final Pointer<Void> handle;
  try {
    handle = loadGlobal(pathPtr);
  } finally {
    calloc.free(pathPtr);
  }

  if (handle == nullptr) {
    // Two known causes, and the message has to serve both callers — the
    // embeddings/speech binding reaches this too, so it must not prescribe a
    // `.task` model, which provides neither embeddings nor speech.
    throw Exception(
      'Failed to load $soname. On Android the usual causes are: API < 30 '
      '(the library hard-references `pthread_cond_clockwait` / '
      '`sem_clockwait`, which do not exist on API 29 and below — see '
      'https://github.com/DenisovAV/flutter_edge_ai/issues/265), or a non-arm64 '
      'ABI (current: ${Abi.current()}; only arm64-v8a ships this library — see '
      'https://github.com/DenisovAV/flutter_edge_ai/issues/250). LiteRT-LM, '
      'its embeddings and speech need arm64 on API 30+.',
    );
  }

  // A non-NULL handle does NOT mean the call did what it was asked to do: if
  // the library was already open, bionic returned the existing soinfo with its
  // original flags. Compare the ambient lookup with the same lookup against the
  // library we are about to drive; asking only "is SOME libLiteRtLm ambient"
  // would pass while a second copy of these symbols shadows ours.
  final lib = DynamicLibrary.open(soname);
  if (_handleAddress(lib, _controlSymbol) == null) return _Scope.notExported;

  final handleProbe = _handleAddress(lib, _probeSymbol);
  final ambientProbe = _ambientAddress(_probeSymbol);

  // An agreeing "no" is still agreement: no other copy is in scope, and a
  // library without the accessor is refused when the client resolves it.
  if (handleProbe == ambientProbe) return _Scope.agrees;

  return ambientProbe == null ? _Scope.poisoned : _Scope.shadowed;
}

String _shadowedBy(String soname) =>
    'A different copy of the LiteRT-LM symbols is in the default search scope, '
    'so the stream-callback ABI would be decided from that copy while '
    'generation runs against $soname. Something in the app or a dependency '
    'ships or statically links its own libLiteRtLm.';

String _notExported(String soname) =>
    '$soname loaded but does not export $_controlSymbol. This is not a '
    'load-order problem: the bundled native library is not a libLiteRtLm this '
    'version of litertlm_dart can drive. Usually a stale native '
    'cache — remove the litertlm_dart native cache directory and rebuild.';

String _poisonedBy(String soname) =>
    'Something opened $soname with a plain DynamicLibrary.open (or '
    'System.loadLibrary, which is RTLD_NOW without RTLD_GLOBAL) before this '
    'call, and bionic does not promote an already-loaded library, so the '
    'condition is permanent for this process — a Flutter hot restart will '
    'NOT clear it, since linker state outlives the isolate; a full app '
    'restart is required. Load it before litertlm_dart does and with '
    'RTLD_GLOBAL. Note that a Java `System.loadLibrary` cannot request '
    'RTLD_GLOBAL at all, so from Java the only remedy is not to preload it.';

/// Deliberately `print`: `dart:developer`'s `log` is compiled out in product
/// mode, which is exactly the build where a third-party load-order conflict
/// gets debugged. `print` reaches logcat there. This fires only in an abnormal
/// process state.
// ignore: avoid_print
void _warn(String message) => print('[LiteRtLm] WARNING: $message');

void _assertAndroid(String fn) {
  if (Platform.isAndroid) return;
  throw UnsupportedError(
    '$fn is Android-only: no other platform needs a default-scope preload — '
    'see the header of litert_default_scope.dart. It also hardcodes the '
    'Android/Linux `libStreamProxy.so` name, which is wrong on Apple '
    '(.dylib in a framework) and Windows (StreamProxy.dll).',
  );
}

/// Opens [soname] for a caller that resolves symbols through the returned
/// handle and does not need them to be ambient.
///
/// That is `LiteRtBindings` and everything in flutter_edge_ai_speech: they use
/// `_lib.lookupFunction`, which ignores RTLD_GLOBAL entirely, so they work
/// whether or not the preload takes. They come through here to avoid POISONING
/// the process for a later `.litertlm` generation, not because they need the
/// result — so a failed preload logs through [_warn] and carries on rather than
/// breaking an app over a condition it does not depend on.
DynamicLibrary openLiteRtLmPreferringDefaultScope(String soname) {
  _assertAndroid('openLiteRtLmPreferringDefaultScope');
  final scope = _loadAndVerify(
    soname,
    proxyFailureContext:
        'This call site resolves through its own handle and is unaffected, but '
        'a `.litertlm` generation in this process will fail.',
  );
  final tail =
      'This call site does not need them (it resolves through its own '
      'handle), but a `.litertlm` generation in this process will throw.';
  switch (scope) {
    case _Scope.agrees:
    case _Scope.proxyUnavailable: // already reported, with its own cause
      break;
    case _Scope.poisoned:
      _warn(
        '$soname is loaded but its symbols are not in the default search '
        'scope. ${_poisonedBy(soname)} $tail',
      );
    case _Scope.notExported:
      _warn('${_notExported(soname)} $tail');
    case _Scope.shadowed:
      _warn('${_shadowedBy(soname)} $tail');
  }
  return DynamicLibrary.open(soname);
}

/// Opens [soname] for the `.litertlm` inference path and throws when its
/// exports did not reach the default search scope, or another copy's did:
/// past either, an ambient lookup of the LiteRT-LM symbols finds nothing or
/// that other copy instead of the library generation runs on.
DynamicLibrary openLiteRtLmRequiringDefaultScope(String soname) {
  _assertAndroid('openLiteRtLmRequiringDefaultScope');
  final scope = _loadAndVerify(
    soname,
    proxyFailureContext: 'The `.litertlm` inference path needs it.',
  );
  switch (scope) {
    case _Scope.agrees:
      return DynamicLibrary.open(soname);
    case _Scope.poisoned:
      // MUST stay an Error, not an Exception: the backend fallback (core's
      // `initializeWithBackendFallback`, which the adapter runs) takes an
      // Exception as a failed attempt, so one here would be retried once per
      // backend, each on the same poisoned process, and only the last
      // attempt reported.
      throw StateError(
        '$soname is loaded but its symbols are not in the default search '
        'scope. ${_poisonedBy(soname)} Continuing would register the wrong '
        'stream-callback ABI and corrupt generated text. See '
        'https://github.com/DenisovAV/flutter_edge_ai/issues/447',
      );
    case _Scope.shadowed:
      throw StateError(
        '${_shadowedBy(soname)} Continuing would register the wrong '
        'stream-callback ABI and corrupt generated text. See '
        'https://github.com/DenisovAV/flutter_edge_ai/issues/447',
      );
    case _Scope.notExported:
      // Not a StateError by accident: the backend fallback takes an
      // Exception as a failed attempt, so one here would be retried per
      // backend while the real cause went unreported.
      throw StateError(_notExported(soname));
    case _Scope.proxyUnavailable:
      throw StateError(
        'libStreamProxy.so is missing or would not load, so $soname could not '
        'be put into the default search scope and the stream-callback ABI '
        'cannot be probed. Both libraries ship in one native archive, so this '
        'points at a partial or stale native cache: run `flutter clean` and '
        'remove the litertlm_dart native cache directory. See '
        'https://github.com/DenisovAV/flutter_edge_ai/issues/447',
      );
  }
}
