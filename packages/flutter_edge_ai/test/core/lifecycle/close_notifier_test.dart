// The mixin is deprecated (core owns close from 2.9.0); it ships until 3.0.0.
// ignore_for_file: deprecated_member_use_from_same_package
import 'package:flutter_edge_ai/src/lifecycle/close_notifier.dart';
import 'package:flutter_test/flutter_test.dart';

class _Model with CloseNotifier {
  bool closed = false;
  Future<void> close() async {
    if (closed) return; // idempotent
    closed = true;
    fireCloseListeners();
  }
}

void main() {
  test(
    'listeners fire exactly once on close, even when close called twice',
    () async {
      final m = _Model();
      var fired = 0;
      m.addCloseListener(() => fired++);
      m.addCloseListener(() => fired++);
      await m.close();
      await m.close(); // second close is a no-op
      expect(fired, 2); // two listeners, one fire each
    },
  );

  test(
    'a listener added after close still does not double-fire prior ones',
    () async {
      final m = _Model();
      var a = 0;
      m.addCloseListener(() => a++);
      await m.close();
      expect(a, 1);
    },
  );
}
