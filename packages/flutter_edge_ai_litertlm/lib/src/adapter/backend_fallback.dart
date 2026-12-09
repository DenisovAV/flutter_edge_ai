// The LLM engine's backend fallback: core's `initializeWithBackendFallback`
// over the load plan's backends, with what is LiteRT-LM's own — the notices
// an app sees when its request could not be honoured (the model file's
// reason, the NPU vendors), the NPU skip and the fatal errors.

import 'dart:async';
import 'dart:ffi';

import 'package:flutter_edge_ai/engine.dart';

import 'package:litertlm_dart/internal_io.dart' hide ActivationDataType;
import 'runtime_mapping.dart';

String _wire(PreferredBackend backend) => ffiBackendWireName(backend.toRuntime);

Future<({T client, PreferredBackend activeBackend})> initializeFfiRuntime<T>({
  required PreferredBackend? preferredBackend,
  required String logTag,
  required T Function() createClient,
  required Future<void> Function(T client, PreferredBackend backend)
  initializeClient,
  // FutureOr: LiteRtLmFfiClient.shutdown() is async (it waits for in-flight
  // conversation creates before engine_delete); test fakes tear down
  // synchronously. Awaiting covers both, so a failed backend is fully released
  // before the next one allocates an engine; a shutdown that throws ends the
  // loop (core's initializeWithBackendFallback).
  required FutureOr<void> Function(T client) shutdownClient,
  // Why npu is off when it is not tried: the build's stack or the device's
  // probe (`chooseNpuVendor`); null words it from the host ([npuNoVendorReason]).
  String? npuUnavailableBecause,
  // The backends to try, in order: what the caller decided (the LLM engine
  // does, from the bundle: `planLiteRtLmLoad`), or [ffiBackendFallbackOrder].
  required List<PreferredBackend> backends,
  // Why the caller left a backend of the request out of [backends] — the
  // model file rules it out (`LiteRtLmLoadPlan.dropped`). The notice below
  // says that instead of a reason about the host.
  Map<PreferredBackend, String> droppedBecause = const {},
  // An attempt whose failure means the backend is not there at all rather
  // than that it failed (an NPU this device cannot reach): with backends left
  // it is dropped with the notice a request that cannot be honoured gets,
  // and is no attempt; as the last one it is a failed attempt.
  bool Function(PreferredBackend backend, Object error)? skipAttempt,
  // An error no other backend can avoid: thrown as it is, except an NPU an
  // encoder needs out of reach, which is one NPU attempt (below).
  bool Function(Object error)? isFatal,
}) async {
  // Checked here, before the notices below, which name the backends left.
  if (backends.isEmpty) {
    throw StateError('No FFI backend candidates are available.');
  }

  // Said out loud rather than dropped: the request cannot be honoured here, and
  // a caller who reads `activeBackend` will see gpu or cpu with no explanation
  // of why the thing they asked for is absent.
  //
  // `print`, the one channel that reaches both a release build and a
  // `flutter run` terminal: `gemmaLog` returns early in release, and
  // flutter_tools never subscribes to the VM-service `Logging` stream that
  // `developer.log` writes to. An explicit request overridden is an abnormal
  // state, so this costs nothing in the normal case — the same reasoning as
  // `_warn` in litert_default_scope.dart.
  final fileReason = preferredBackend == null
      ? null
      : droppedBecause[preferredBackend];
  if (fileReason != null && !backends.contains(preferredBackend)) {
    // ignore: avoid_print
    print(
      '[flutter_edge_ai] WARNING: $logTag '
      '${_wire(preferredBackend!)} was requested, but '
      '$fileReason — trying ${backends.map(_wire).join(" -> ")} '
      'instead. InferenceModel.activeBackend names what actually ran.',
    );
  } else if (preferredBackend == PreferredBackend.npu &&
      !backends.contains(PreferredBackend.npu)) {
    final reason =
        npuUnavailableBecause ?? npuNoVendorReason('${Abi.current()}');
    // ignore: avoid_print
    print(
      '[flutter_edge_ai] WARNING: $logTag npu was requested, but $reason — '
      'trying ${backends.map(_wire).join(" -> ")} instead. NPU '
      'runs on ${npuSentenceList(NpuStack.values.map(whereNpuRuns))}. '
      'InferenceModel.activeBackend names what actually ran.',
    );
  }

  return initializeWithBackendFallback<T>(
    backends: backends,
    logTag: logTag,
    createClient: createClient,
    initializeClient: initializeClient,
    shutdownClient: shutdownClient,
    wireName: _wire,
    isFatal: isFatal,
    // An NPU an encoder needs, out of reach, whatever the text backend: one
    // NPU attempt that failed, as it always was.
    fatalError: (backend, error, stackTrace, _) =>
        backend != PreferredBackend.npu &&
            error is NpuDispatchUnavailableException
        ? BackendInitException(
            attempts: [
              BackendInitAttemptFailure(
                backend: PreferredBackend.npu,
                error: error,
                stackTrace: stackTrace,
              ),
            ],
          )
        : error,
    skipAttempt: skipAttempt,
    skipNotice: (backend, error, rest) =>
        '${_wire(backend)} was requested, '
        'but ${error is NpuDispatchUnavailableException ? error.message : error} '
        '— trying ${rest.map(_wire).join(" -> ")} instead. NPU runs on '
        '${npuSentenceList(NpuStack.values.map(whereNpuRuns))}. '
        'InferenceModel.activeBackend names what actually ran.',
  );
}
