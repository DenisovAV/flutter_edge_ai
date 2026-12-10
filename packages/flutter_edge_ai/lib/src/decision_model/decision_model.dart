// The decision role's runtime (design 12.1): a DecisionModel a provider
// builds from a decision model file, and the Decider core builds around the
// engine's narrow DecisionSession.

import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
import 'package:flutter_edge_ai/src/lifecycle/model_close_gate.dart'
    show ModelCloseGate;
import 'package:flutter_edge_ai/src/decision/decider.dart';
import 'package:flutter_edge_ai/src/decision/decider_exceptions.dart';
import 'package:flutter_edge_ai/src/decision/decider_option.dart';
import 'package:flutter_edge_ai/src/decision_model/decision_model_provider.dart';
import 'package:flutter_edge_ai/src/domain/platform_types.dart'
    show PreferredBackend;
import 'package:flutter_edge_ai/src/embedding/embedding_modality.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart'
    show CancelToken;
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show DecisionModelSpec;
import 'package:meta/meta.dart'
    show experimental, nonVirtual, protected, visibleForTesting;

/// How a decision model's probabilities are calibrated: an engine's own
/// subtype (its temperature, threshold, …), or [DecisionCalibration.fromModel]
/// for the values the model file carries. A provider refuses a subtype it
/// does not know with [ArgumentError].
@experimental
abstract base class DecisionCalibration {
  const DecisionCalibration();

  /// The calibration the model file carries.
  const factory DecisionCalibration.fromModel() = ModelDecisionCalibration;
}

/// [DecisionCalibration.fromModel]: the calibration the model file carries.
@experimental
final class ModelDecisionCalibration extends DecisionCalibration {
  const ModelDecisionCalibration();
}

/// What `DecisionModel.createDecider` asks the engine for, checked against
/// the model's description.
@experimental
final class DecisionSessionRequest {
  DecisionSessionRequest._({
    required this.question,
    required List<DeciderOption> options,
    required this.questionType,
    required this.calibration,
    required this.instructions,
    required this.cancelToken,
  }) : options = List.unmodifiable(options);

  final String question;

  /// The options of a choice question, in the order given; empty for a Noul
  /// or a Score question. Unmodifiable.
  final List<DeciderOption> options;

  final DeciderQuestionType questionType;

  final DecisionCalibration calibration;

  final String? instructions;

  final CancelToken? cancelToken;
}

/// The engine's answerer for one question over one model, which core wraps
/// in a `Decider`.
@experimental
abstract interface class DecisionSession {
  /// The answer to [request], whose candidates are the session's options
  /// (all of them: a decision model's decider has no `among`). Throws
  /// `DeciderInputTooLongException` for a request longer than the model's
  /// window, never truncating it.
  Future<DeciderAnswer> answer(
    DeciderRequest request, {
    CancelToken? cancelToken,
  });

  /// Frees the session; idempotent.
  Future<void> close();
}

/// A loaded decision model, from `getActiveDecisionModel`.
/// Its deciders borrow it: closing the model closes every decider it
/// created.
@experimental
abstract base class DecisionModel {
  DecisionModel();

  /// The model's spec.
  DecisionModelSpec get spec;

  /// What it can do.
  DecisionModelDescription get description;

  /// Where it runs.
  PreferredBackend get activeBackend;

  /// Whether [close] has ended.
  @nonVirtual
  bool get isClosed => _closed;

  /// [listener] runs once when the model has closed; at once when it has.
  @nonVirtual
  void addCloseListener(VoidCallback listener) {
    if (_closed) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }

  /// Closes the model: its deciders first (a `choose` still running fails
  /// with `DeciderCancelledException`), each session's close awaited, then
  /// the engine's [closeModel]; then the close listeners run. Idempotent: a
  /// second call returns the first one's future. An engine that has to stop
  /// on its own calls this too.
  ///
  /// A close that has not ended after 60 seconds (a
  /// session that will not close, or a `createDecider` whose session never
  /// opens) fails the call with [TimeoutException] and says so in release
  /// builds; the close keeps running and ends when they do.
  @nonVirtual
  Future<void> close() {
    // Called from inside an openSession (an engine that gives up on its
    // model): the close does not wait for that opening, which cannot end
    // before it does.
    if (Zone.current[_openingKey] case final Future<void> opening) {
      _opening.remove(opening);
    }
    final closing = _startClose();
    final limit = debugDecisionCloseLimit ?? ModelCloseGate.defaultLimit;
    return closing.timeout(
      limit,
      onTimeout: () {
        // `print`: release builds are where a model left resident is debugged.
        // ignore: avoid_print
        print(
          '[flutter_edge_ai] WARNING: the decision model ${spec.name} has not '
          'finished closing after ${limit.inSeconds} s (a session that does '
          'not close, or one still opening); its close keeps running.',
        );
        throw TimeoutException(
          'The decision model ${spec.name} has not finished closing; its '
          'close keeps running.',
          limit,
        );
      },
    );
  }

  /// The engine's session for [request]; core checks [request] against
  /// [description] first and builds the [Decider] around the session.
  @protected
  Future<DecisionSession> openSession(DecisionSessionRequest request);

  /// Frees the engine's model. Core calls it once, from [close], after
  /// every session of it has closed.
  @protected
  Future<void> closeModel();

  final _deciders = <_SessionDecider>{};
  final _opening = <Future<void>>{};
  final _listeners = <VoidCallback>[];
  Future<void>? _closeFuture;
  var _closed = false;

  /// Set when [close] starts: no decider is created from then on.
  var _closing = false;

  /// The close, started here or already running. Set before it starts:
  /// what it runs synchronously (an engine's session close) may call close
  /// again, which then joins it.
  Future<void> _startClose() {
    if (_closeFuture case final closing?) {
      // From inside the close itself (an engine's session close or
      // closeModel that closes its model): joined, never awaited, which
      // would wait on itself.
      return identical(Zone.current[_closingKey], this)
          ? Future<void>.value()
          : closing;
    }
    final done = Completer<void>();
    _closeFuture = done.future;
    done.complete(runZoned(zoneValues: {_closingKey: this}, _closeAll));
    return done.future;
  }

  Future<void> _closeAll() async {
    _closing = true;
    try {
      // Until none is left: a createDecider that had passed its checks may
      // still add one while an earlier session closes.
      while (_deciders.isNotEmpty || _opening.isNotEmpty) {
        if (_deciders.isEmpty) {
          // A createDecider still opening its session: it closes the session
          // itself on seeing the close, or adds its decider; then again.
          await Future.wait([..._opening]);
          continue;
        }
        final decider = _deciders.first;
        decider._closed = true;
        _deciders.remove(decider);
        try {
          await decider._session.close();
        } catch (e) {
          warnInRelease('A decision session of ${spec.name} did not close: $e');
        }
      }
      await closeModel();
    } finally {
      _closed = true;
      final listeners = [..._listeners];
      _listeners.clear();
      for (final listener in listeners) {
        try {
          listener();
        } catch (e) {
          warnInRelease('A close listener of ${spec.name} failed: $e');
        }
      }
    }
  }

  /// The engine error that made core close it, if one did: a decider whose
  /// own request then fails reports that, not a cancel.
  Object? _failure;

  /// A decider for [question] over this model.
  ///
  /// [options] are required for a [DeciderQuestionType.choice] question
  /// (unique ids, at most `description.maxOptions`) and must be empty for a
  /// Noul or a Score question: [ArgumentError] otherwise, as for an empty
  /// [question]. A [questionType] the model does not answer is
  /// [DeciderUnsupportedException]. [cancelToken] fails it with
  /// [DeciderCancelledException]; a closed model with [StateError]. A model
  /// closed while a decider's `choose` runs fails that `choose` with
  /// [DeciderCancelledException].
  @nonVirtual
  Future<Decider> createDecider({
    required String question,
    List<DeciderOption> options = const [],
    DeciderQuestionType questionType = DeciderQuestionType.choice,
    DecisionCalibration calibration = const DecisionCalibration.fromModel(),
    String? instructions,
    CancelToken? cancelToken,
  }) async {
    if (isClosed || _closing) {
      throw StateError('The decision model ${spec.name} is closed.');
    }
    if (question.trim().isEmpty) {
      throw ArgumentError.value(question, 'question', 'is empty');
    }
    if (!description.questionTypes.contains(questionType)) {
      throw DeciderUnsupportedException(
        '${spec.name} answers '
        '${description.questionTypes.map((t) => t.name).join(', ')} '
        'questions, not ${questionType.name}.',
      );
    }
    final choice = identical(questionType, DeciderQuestionType.choice);
    if (choice && options.isEmpty) {
      throw ArgumentError.value(
        options,
        'options',
        'a choice question needs options',
      );
    }
    if (!choice && options.isNotEmpty) {
      throw ArgumentError.value(
        options,
        'options',
        'a ${questionType.name} question takes no options',
      );
    }
    final ids = <String>{};
    for (final option in options) {
      if (!ids.add(option.id)) {
        throw ArgumentError.value(option.id, 'options', 'repeats an id');
      }
    }
    if (description.maxOptions case final max? when options.length > max) {
      throw ArgumentError.value(
        options.length,
        'options',
        'is more than the $max options ${spec.name} takes',
      );
    }
    throwIfDeciderCancelled(cancelToken);
    // One copy, for the session and the decider: the caller's list may change.
    final copy = List<DeciderOption>.unmodifiable(options);
    // Tracked until this session is a decider or closed: a close that
    // starts meanwhile waits for it, so no session outlives closeModel.
    final opening = Completer<void>();
    _opening.add(opening.future);
    void opened() {
      if (_opening.remove(opening.future)) opening.complete();
    }

    final DecisionSession session;
    try {
      session = await runZoned(
        zoneValues: {_openingKey: opening.future},
        () => openSession(
          DecisionSessionRequest._(
            question: question,
            options: copy,
            questionType: questionType,
            calibration: calibration,
            instructions: instructions,
            cancelToken: cancelToken,
          ),
        ),
      );
    } on DeciderException {
      opened();
      rethrow;
    } on ArgumentError {
      opened();
      rethrow;
    } catch (e, st) {
      // Before the retire: its close waits for every open still running.
      opened();
      // A cancel the engine reported in its own words closes nothing.
      throwIfDeciderCancelled(cancelToken);
      await _retireAfterFailure(this, e);
      Error.throwWithStackTrace(
        DeciderEngineException(
          '${spec.name} could not open a decision session, and was closed: '
          '$e',
          cause: e,
        ),
        st,
      );
    }
    if ((cancelToken?.isCancelled ?? false) || isClosed || _closing) {
      try {
        await session.close();
      } catch (e) {
        warnInRelease('A decision session of ${spec.name} did not close: $e');
      } finally {
        opened();
      }
      throwIfDeciderCancelled(cancelToken);
      throw StateError('The decision model ${spec.name} is closed.');
    }
    final decider = _SessionDecider(this, session, copy, questionType);
    _deciders.add(decider);
    opened();
    return decider;
  }
}

/// Core's [Decider] over a [DecisionSession].
final class _SessionDecider extends Decider {
  _SessionDecider(this._model, this._session, this.options, this._type);

  final DecisionModel _model;
  final DecisionSession _session;
  final DeciderQuestionType _type;
  var _closed = false;

  @override
  final List<DeciderOption> options;

  @override
  DeciderCapabilities get capabilities => DeciderCapabilities(
    modalities: const {EmbeddingModality.text},
    calibratedProbabilities: true,
    supportsContext: false,
    supportsAmong: false,
    storable: false,
    questionType: _type,
  );

  @override
  bool get isClosed => _closed || _model.isClosed;

  @override
  Future<DeciderAnswer> decide(DeciderRequest request) async {
    if (isClosed) {
      throw StateError(
        _closed ? 'The decider is closed.' : 'The decider\'s model is closed.',
      );
    }
    final DeciderAnswer answer;
    try {
      answer = await _session.answer(request, cancelToken: request.cancelToken);
    } on DeciderException {
      rethrow;
    } on ArgumentError {
      rethrow;
    } catch (e, st) {
      // A cancel of this request, or a close of this decider or (by the
      // app) of its model, ends it; it closes nothing more.
      if (request.cancelToken?.isCancelled ?? false) {
        throw const DeciderCancelledException();
      }
      // Core closed the model for another request's engine failure: this
      // one failed with the engine too.
      if (_model._failure case final failure?) {
        Error.throwWithStackTrace(
          DeciderEngineException(
            '${_model.spec.name} failed ($failure), and was closed: $e',
            cause: e,
          ),
          st,
        );
      }
      if (_closed || _model.isClosed) throw const DeciderCancelledException();
      // A failed engine is not served again: the model is closed through
      // its cache, and the next getActiveDecisionModel builds it anew.
      await _retireAfterFailure(_model, e);
      Error.throwWithStackTrace(
        DeciderEngineException(
          '${_model.spec.name} failed while deciding, and was closed: $e',
          cause: e,
        ),
        st,
      );
    }
    // A close while it ran drops its answer.
    if (isClosed) throw const DeciderCancelledException();
    return answer;
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _model._deciders.remove(this);
    await _session.close();
  }
}

/// Closes [model] as core does (a replacement, an uninstall, an engine
/// failure): as [DecisionModel.close], which closes and awaits its sessions
/// before the engine's model, but without its caller's time limit. The
/// cache's close gate bounds its own waiters and stays held until this
/// ends, so no build and no removal of the files runs while any of the
/// model still does, however long that is.
Future<void> closeDecisionModel(DecisionModel model) {
  if (Zone.current[_openingKey] case final Future<void> opening) {
    model._opening.remove(opening);
  }
  return model._startClose();
}

/// Marks the zone a model's close runs in with the model.
final _closingKey = Object();

/// Marks the zone an `openSession` runs in with its opening.
final _openingKey = Object();

/// A shorter limit for [DecisionModel.close], for tests.
@visibleForTesting
Duration? debugDecisionCloseLimit;

/// Whether core or the app has started closing [model]: its cache does not
/// hand it out again.
bool isDecisionModelRetired(DecisionModel model) =>
    model.isClosed || model._closing;

final _retirers = Expando<Future<void> Function()>('DecisionModelRetirer');

/// How core closes [model] after an engine failure: through the cache that
/// holds it, so a caller never gets it while it closes.
void retireDecisionModelThrough(
  DecisionModel model,
  Future<void> Function() retire,
) => _retirers[model] = retire;

/// Closes [model] after the engine error [cause]. A close that fails is
/// said in release builds; [cause] stays the error the caller gets.
Future<void> _retireAfterFailure(DecisionModel model, Object cause) async {
  model._failure ??= cause;
  try {
    await (_retirers[model]?.call() ?? closeDecisionModel(model));
  } catch (e) {
    warnInRelease(
      'The decision model ${model.spec.name} did not close after its engine '
      'failed ($cause): $e',
    );
  }
}
