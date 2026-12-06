// What AnySyncLifecycle's default failure report keys on. Not exported:
// lib/lifecycle.dart and its tests import it.
import '../flutter_edge_ai_any.dart';
import 'native/any_status.dart' show AnyShimException;

/// What makes two failures "of another kind" for the default report: the
/// exception type and its cause (a busy or not-ready reason, a local index
/// error kind, or the native status behind it).
String lifecycleFailureKind(Object e) {
  final cause = switch (e) {
    AnySyncBusyException(:final reason) => reason.name,
    AnySyncNotReadyException(:final reason) => reason.name,
    AnySyncLocalIndexException(:final kind) => kind.name,
    AnySyncException(cause: final AnyShimException c) => c.status.name,
    _ => '',
  };
  return '${e.runtimeType}:$cause';
}
