// The decision role's runtime (design 12.1): a DecisionModel a provider
// builds from a decision model file, and the Decider core builds around the
// engine's narrow DecisionSession.

import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
import 'package:flutter_edge_ai/src/lifecycle/core_closer.dart' show CoreCloser;
import 'package:flutter_edge_ai/src/decision/answer_space.dart';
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
import 'package:meta/meta.dart' show experimental, nonVirtual, protected;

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

  /// The answer space as the caller gave it, in the order given.
  /// Unmodifiable. Core has checked its shape: a choice question's options;
  /// a score question's levels `"0"` … `"K − 1"`, lowest first, K ≥ 2, each
  /// with its text in `description`, or empty when the caller passed none
  /// (the provider's own levels); a noul question's `no` and `yes`, or empty
  /// when the caller passed none (core adds nothing). `examples` are as the
  /// caller gave them.
  ///
  /// A provider refuses with [ArgumentError] any part of the request it
  /// cannot use (the `examples`, a noul question's descriptions), and a
  /// score request whose levels differ from those of its own file; it never
  /// ignores them. Core cannot tell that a description was ignored, or that
  /// a provider echoes the request's legend but scores its own levels: that
  /// is the provider's contract.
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
  /// (all of them: a decision model's decider has no `among`; none for a noul
  /// question created without options). A score answer to a request with
  /// levels has exactly the request's descriptions by level id as its
  /// `legend`; core refuses another with [StateError]. Throws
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
  DecisionModel() {
    CoreCloser.attach(this, _closer);
  }

  /// This model's close (core's, shared by every role).
  late final _closer = CoreCloser(
    label: () => 'The decision model ${spec.name}',
    engineClose: closeModel,
  );

  /// The model's spec.
  DecisionModelSpec get spec;

  /// What it can do.
  DecisionModelDescription get description;

  /// Where it runs.
  PreferredBackend get activeBackend;

  /// Whether this object's close has started (or ended): for the engine,
  /// which refuses new work from then on.
  @protected
  @nonVirtual
  bool get isClosing => _closer.isRetired;

  /// Whether [close] has ended.
  @nonVirtual
  bool get isClosed => _closer.isClosed;

  /// [listener] runs once when the model has closed; at once when it has.
  @nonVirtual
  void addCloseListener(VoidCallback listener) =>
      _closer.addCloseListener(listener);

  /// Closes the model: its deciders first (a `choose` still running fails
  /// with `DeciderCancelledException`), each session's close awaited, then
  /// the engine's [closeModel]; then the close listeners run, even when
  /// [closeModel] throws. Idempotent: a second call returns the first
  /// one's future. An engine that has to stop on its own calls this too.
  ///
  /// A close that has not ended after 60 seconds (a
  /// session that will not close, or a `createDecider` whose session never
  /// opens) fails the call with [TimeoutException] and says so in release
  /// builds; the close keeps running and ends when they do.
  @nonVirtual
  Future<void> close() => _closer.close();

  /// The engine's session for [request]; core checks [request] against
  /// [description] first and builds the [Decider] around the session.
  @protected
  Future<DecisionSession> openSession(DecisionSessionRequest request);

  /// Frees the engine's model. Core calls it once, from [close], after
  /// every session of it has closed.
  @protected
  Future<void> closeModel();

  /// The engine error that made core close it, if one did: a decider whose
  /// own request then fails reports that, not a cancel.
  Object? _failure;

  /// A decider for [question] over this model.
  ///
  /// [options] are the answer space:
  ///
  /// - [DeciderQuestionType.choice]: the options, required, unique ids, at
  ///   most `description.maxOptions`.
  /// - [DeciderQuestionType.noul]: empty, or exactly `no` and `yes` in that
  ///   order, each optionally with a description. Core does not add them
  ///   when empty. (`InferenceModel.createDecider` has no empty form: its
  ///   file's `no`/`yes` are the options there.)
  /// - [DeciderQuestionType.score]: empty, for a provider whose levels come
  ///   from its own file (core then checks no legend), or the levels `"0"`,
  ///   `"1"`, … `"K − 1"`, lowest first, K ≥ 2, each with its text in
  ///   `description`, at most `description.maxLevels` (`maxOptions` when
  ///   that is null) of them. The answer's `legend` must then equal those
  ///   texts by level id, exactly; another one is a [StateError] from
  ///   `choose` naming the difference, and the model stays open.
  ///
  /// `DeciderOption.examples` are passed to the provider as given; a
  /// provider that cannot use them refuses them with [ArgumentError]. Any
  /// other shape is [ArgumentError], as for an empty [question]. A
  /// [questionType] the model does not answer is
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
    if (_closer.isRetired) {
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
    final score = identical(questionType, DeciderQuestionType.score);
    if (choice && options.isEmpty) {
      throw ArgumentError.value(
        options,
        'options',
        'a choice question needs options',
      );
    }
    final space = [
      for (final o in options) (id: o.id, description: o.description),
    ];
    if (identical(questionType, DeciderQuestionType.noul)) {
      if (options.isNotEmpty && !isNoulOptions(space)) {
        throw ArgumentError.value(
          options,
          'options',
          'a noul question\'s options are empty, or "no" and "yes" in that '
              'order; got [${options.map((o) => o.id).join(', ')}]',
        );
      }
    } else if (score) {
      // Empty options are the provider's own levels: nothing to check, and
      // no legend to compare (see the dartdoc).
      if (options.isNotEmpty) {
        if (scoreLevelsFault(space) case (:final fault, :final index)) {
          throw ArgumentError.value(options, 'options', switch (fault) {
            ScoreLevelsFault.wrongId =>
              'a score question\'s options are the levels "0", "1", … '
                  'lowest first; options[$index] has the id '
                  '"${options[index].id}", expected "$index"',
            ScoreLevelsFault.missingText =>
              'a score question\'s options are the levels "0", "1", … each '
                  'with a description; options[$index] (level "$index") '
                  'has none',
            ScoreLevelsFault.tooFewLevels =>
              'a score question has at least two levels; got $index',
          });
        }
      }
    } else {
      final ids = <String>{};
      for (final option in options) {
        if (!ids.add(option.id)) {
          throw ArgumentError.value(option.id, 'options', 'repeats an id');
        }
      }
    }
    final max = score
        ? description.maxLevels ?? description.maxOptions
        : description.maxOptions;
    if ((choice || score) && max != null && options.length > max) {
      throw ArgumentError.value(
        options.length,
        'options',
        'is more than the $max ${score ? 'levels' : 'options'} '
            '${spec.name} takes',
      );
    }
    throwIfDeciderCancelled(cancelToken);
    // One copy, for the session and the decider: the caller's list may change.
    final copy = List<DeciderOption>.unmodifiable(options);
    // The open, and what it does with the session, is one open of the
    // model's close: a close that starts meanwhile waits for it, so no
    // session outlives closeModel. An engine failure is answered after it,
    // since retiring the model waits for every open still running.
    final (decider, failure, failureStack) = await _closer.opening(() async {
      final DecisionSession session;
      try {
        session = await _closer.runInEngine(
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
        rethrow;
      } on ArgumentError {
        rethrow;
      } catch (e, st) {
        return (null, e, st);
      }
      if ((cancelToken?.isCancelled ?? false) || _closer.isRetired) {
        try {
          await _closer.runInEngine(session.close);
        } catch (e, st) {
          warnInRelease(
            'A decision session of ${spec.name} did not close: $e\n$st',
          );
        }
        return (null, null, null);
      }
      final decider = _SessionDecider(this, session, copy, questionType);
      // Closed with the model, first; it stays tracked until its own close
      // has ended, so the model's close always awaits it.
      decider._untrack = _closer.track(decider, decider._closeSession);
      return (decider, null, null);
    });
    if (failure != null) {
      // A cancel the engine reported in its own words closes nothing.
      throwIfDeciderCancelled(cancelToken);
      await _retireAfterFailure(this, failure);
      Error.throwWithStackTrace(
        DeciderEngineException(
          '${spec.name} could not open a decision session, and was closed: '
          '$failure',
          cause: failure,
        ),
        failureStack!,
      );
    }
    if (decider == null) {
      throwIfDeciderCancelled(cancelToken);
      throw StateError('The decision model ${spec.name} is closed.');
    }
    return decider;
  }
}

/// Core's [Decider] over a [DecisionSession].
final class _SessionDecider extends Decider {
  _SessionDecider(this._model, this._session, this.options, this._type)
    : _legend =
          identical(_type, DeciderQuestionType.score) && options.isNotEmpty
          ? scoreLegendOf([
              for (final o in options) (id: o.id, description: o.description),
            ])
          : null;

  /// A score question's expected legend, from its levels; null for any other
  /// question and for a score question created without levels.
  final Map<String, String>? _legend;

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
  bool get isClosed => _closed || _model._closer.isRetired;

  @override
  Future<DeciderAnswer> decide(DeciderRequest request) async {
    if (isClosed) {
      throw StateError(
        _closed ? 'The decider is closed.' : 'The decider\'s model is closed.',
      );
    }
    final DeciderAnswer answer;
    try {
      answer = await _model._closer.runInEngine(
        () => _session.answer(request, cancelToken: request.cancelToken),
      );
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
      if (_closed || _model._closer.isRetired) {
        throw const DeciderCancelledException();
      }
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
    // A provider that answers a score question on levels of its own breaks
    // the request, not its engine: the model stays open.
    // A cancelled call drops the answer, however it differs.
    throwIfDeciderCancelled(request.cancelToken);
    if (_legend case final expected?) {
      if (scoreLegendDifference(answer.legend, expected) case final why?) {
        throw StateError(
          '${_model.spec.name} answered a score question with another legend '
          'than the request\'s levels: $why.',
        );
      }
    }
    return answer;
  }

  @override
  Future<void> close() => _closeSession();

  Future<void>? _sessionClose;

  /// Lets go of it in its model's close (set when it is created).
  void Function()? _untrack;

  /// Its session's close, started once (by the app or by the model's close)
  /// and shared. It stays registered with its model until the close ends,
  /// so a model's close always awaits it.
  Future<void> _closeSession() {
    if (_sessionClose case final closing?) return closing;
    _closed = true;
    final done = Completer<void>();
    _sessionClose = done.future;
    done.complete(() async {
      try {
        await _model._closer.runInEngine(_session.close);
      } finally {
        _untrack?.call();
      }
    }());
    return done.future;
  }
}

/// Closes [model] as core does (a replacement, an uninstall, an engine
/// failure): as [DecisionModel.close], which closes and awaits its sessions
/// before the engine's model, but without its caller's time limit. The
/// cache's close gate bounds its own waiters and stays held until this
/// ends, so no build and no removal of the files runs while any of the
/// model still does, however long that is.
Future<void> closeDecisionModel(DecisionModel model) =>
    model._closer.closeUntimed();

/// Whether core or the app has started closing [model]: its cache does not
/// hand it out again.
bool isDecisionModelRetired(DecisionModel model) => model._closer.isRetired;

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
