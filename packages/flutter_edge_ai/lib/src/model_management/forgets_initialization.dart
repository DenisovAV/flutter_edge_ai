/// Internal: a model manager whose memoized initialization (restore of the
/// active models, release of pending copies) `FlutterEdgeAi.dispose()`
/// forgets, so the next `initialize()` runs it again, in the zone and against
/// the registry of that call. Not exported.
abstract interface class ForgetsInitialization {
  void forgetInitialization();
}
