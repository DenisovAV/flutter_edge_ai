// Why a `.litertlm` LLM load failed, as the native engine reports it: the
// error of each attempt of core's `BackendInitException`. Plain Dart,
// exported on every platform, so an app that catches them compiles for the
// web too (the web engine reports its own errors).
//
// BackendInitException and BackendInitAttemptFailure are core's (2.9.0);
// this package re-exports them, as it exported its own up to 1.23, so an app
// importing only this package keeps naming them. The same declarations, so
// importing core too is not ambiguous.
export 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show BackendInitAttemptFailure, BackendInitException;

export 'package:litertlm_dart/internal.dart'
    show LiteRtLmEngineCreateException, NpuDispatchUnavailableException;
