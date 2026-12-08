// Why a `.litertlm` LLM load failed, as the native engine reports it: the
// error of each attempt of core's `BackendInitException`. Plain Dart,
// exported on every platform, so an app that catches them compiles for the
// web too (the web engine reports its own errors).

export 'package:litertlm_dart/internal.dart'
    show LiteRtLmEngineCreateException, NpuDispatchUnavailableException;
