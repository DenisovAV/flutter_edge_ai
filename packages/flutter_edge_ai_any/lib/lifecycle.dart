/// Maps Flutter app lifecycle events to [AnySyncAccount.suspend] and
/// [AnySyncAccount.resume] (design §4.3). The only library of this package
/// that imports Flutter; the main library never exports it.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:meta/meta.dart';

import 'flutter_edge_ai_any.dart';
import 'src/native/any_native.dart' show debugLifecycleRetryBase;

/// What [AnySyncLifecycle] was doing when it failed.
@experimental
enum AnySyncLifecycleOperation { suspend, resume }

/// Suspends [account] when the app goes to the background and resumes it
/// when it comes back: on iOS at once on `paused` (the shim wraps the close
/// in a background task); on Android [androidDelay] after `paused`, so a
/// short trip to another app does not close the SDK. Best effort: the OS may
/// end the process first.
///
/// A suspend or resume that fails is passed to [onFailure], or, without
/// one, to [FlutterError.reportError] (so `FlutterError.onError` and crash
/// reporting see it in every build mode). A resume that
/// failed with a retryable [AnySyncException] (a previous owner still
/// closing, say) is tried again while the app stays in the foreground,
/// after 1 s, doubling to 60 s, until it succeeds; `paused` and [stop]
/// cancel the retries. Other failures, among them
/// [AnySyncBusyReason.previousInstanceFailed], are reported and not
/// retried, as is a failed suspend.
@experimental
final class AnySyncLifecycle with WidgetsBindingObserver {
  AnySyncLifecycle(
    this.account, {
    this.androidDelay = const Duration(seconds: 5),
    this.onFailure,
  });

  final AnySyncAccount account;
  final Duration androidDelay;

  /// Called with the operation and the error of every failed suspend or
  /// resume this observer started, retries included. Null: each failure
  /// goes to [FlutterError.reportError]. An exception it throws is reported
  /// the same way and does not stop the retries.
  @experimental
  final void Function(AnySyncLifecycleOperation operation, Object error)?
  onFailure;

  Timer? _pending;
  Timer? _retry;
  int _failures = 0;
  bool _foreground = false;

  /// Bumped by every lifecycle change and [stop]: a resume's result from an
  /// earlier foreground period schedules nothing.
  int _generation = 0;
  bool _started = false;

  /// Starts listening to [WidgetsBinding.instance].
  void start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
  }

  /// Stops listening; a scheduled suspend and a resume retry are dropped.
  void stop() {
    _foreground = false;
    _cancelRetry();
    _pending?.cancel();
    _pending = null;
    if (!_started) return;
    _started = false;
    WidgetsBinding.instance.removeObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
        _foreground = false;
        _cancelRetry();
        _pending?.cancel();
        if (defaultTargetPlatform == TargetPlatform.android) {
          _pending = Timer(androidDelay, _suspend);
        } else if (defaultTargetPlatform == TargetPlatform.iOS) {
          _suspend();
        }
      case AppLifecycleState.resumed:
        _foreground = true;
        _pending?.cancel();
        _pending = null;
        _cancelRetry();
        _resume();
      case AppLifecycleState.detached ||
          AppLifecycleState.inactive ||
          AppLifecycleState.hidden:
        break;
    }
  }

  void _cancelRetry() {
    _generation++;
    _retry?.cancel();
    _retry = null;
    _failures = 0;
  }

  void _resume() {
    final generation = _generation;
    bool current() => _foreground && generation == _generation;
    // A no-op unless suspended.
    account.resume().then(
      (_) {
        if (current()) _failures = 0;
      },
      onError: (Object e) {
        // The retry is scheduled before the app hears of the failure, so a
        // callback that throws cannot stop it.
        if (current() && e is AnySyncException && e.retryable) {
          _failures++;
          final base =
              debugLifecycleRetryBase * (1 << (_failures - 1).clamp(0, 6));
          final wait = base > _maxRetry ? _maxRetry : base;
          _retry?.cancel();
          _retry = Timer(wait, () {
            _retry = null;
            if (current()) _resume();
          });
        }
        _report(AnySyncLifecycleOperation.resume, e);
      },
    );
  }

  static const _maxRetry = Duration(seconds: 60);

  void _suspend() {
    _pending = null;
    // A no-op unless open.
    account.suspend().then<void>(
      (_) {},
      onError: (Object e) => _report(AnySyncLifecycleOperation.suspend, e),
    );
  }

  void _report(AnySyncLifecycleOperation op, Object e) {
    final f = onFailure;
    if (f != null) {
      try {
        f(op, e);
        return;
      } catch (thrown, stack) {
        _reportError(thrown, stack, 'in onFailure for a failed ${op.name}');
        return;
      }
    }
    _reportError(e, null, 'while trying to ${op.name} the any-sync account');
  }

  static void _reportError(Object e, StackTrace? stack, String context) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: e,
        stack: stack,
        library: 'flutter_edge_ai_any',
        context: ErrorDescription(context),
      ),
    );
  }
}
