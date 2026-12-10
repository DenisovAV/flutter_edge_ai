// The decision role's runtime (design 12.1): a DecisionModel a provider
// builds from a decision model file, and the Decider core builds around the
// engine's narrow DecisionSession.

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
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

  /// The options of a choice question, in the order given; empty for a Noul
  /// or a Score question. Unmodifiable.
  final List<DeciderOption> options;

  final DeciderQuestionType questionType;

  final DecisionCalibration calibration;

  final String? instructions;

  final CancelToken? cancelToken;
}

/// The engine's answerer for one question over one model, which core wraps
/// in a `Decider` (design 12.1).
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

/// A loaded decision model (design 12.1), from `getActiveDecisionModel`.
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

  bool get isClosed;

  /// [listener] runs once when the model closes.
  void addCloseListener(VoidCallback listener);

  /// Closes the model and its deciders; idempotent.
  Future<void> close();

  /// The engine's session for [request]; core checks [request] against
  /// [description] first and builds the [Decider] around the session.
  @protected
  Future<DecisionSession> openSession(DecisionSessionRequest request);

  final _deciders = <_SessionDecider>{};
  var _listening = false;

  /// Set when core starts closing it (closeDecisionModel): no decider is
  /// created from then on.
  var _closing = false;

  /// A decider for [question] over this model.
  ///
  /// [options] are required for a [DeciderQuestionType.choice] question
  /// (unique ids, at most `description.maxOptions`) and must be empty for a
  /// Noul or a Score question: [ArgumentError] otherwise, as for an empty
  /// [question]. A [questionType] the model does not answer is
  /// [DeciderUnsupportedException]. [cancelToken] fails it with
  /// [DeciderCancelledException]; a closed model with [StateError].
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
    final DecisionSession session;
    try {
      session = await openSession(
        DecisionSessionRequest._(
          question: question,
          options: options,
          questionType: questionType,
          calibration: calibration,
          instructions: instructions,
          cancelToken: cancelToken,
        ),
      );
    } on DeciderException {
      rethrow;
    } on ArgumentError {
      rethrow;
    } on Exception catch (e) {
      await closeDecisionModel(this);
      throw DeciderEngineException(
        '${spec.name} could not open a decision session, and was closed: $e',
        cause: e,
      );
    }
    if ((cancelToken?.isCancelled ?? false) || isClosed || _closing) {
      await session.close();
      throwIfDeciderCancelled(cancelToken);
      throw StateError('The decision model ${spec.name} is closed.');
    }
    if (!_listening) {
      _listening = true;
      addCloseListener(() {
        for (final decider in [..._deciders]) {
          decider._closeForModel();
        }
      });
    }
    final decider = _SessionDecider(this, session, options, questionType);
    _deciders.add(decider);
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
    } on Exception catch (e) {
      if (isClosed) throw const DeciderCancelledException();
      // A failed engine is not served again: the model is closed, and the
      // next getActiveDecisionModel builds it anew.
      await closeDecisionModel(_model);
      throw DeciderEngineException(
        '${_model.spec.name} failed while deciding, and was closed: $e',
        cause: e,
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

  /// For a model closed by its engine or the app: the session's close is
  /// not awaited here (a close listener is synchronous), and its failure is
  /// said, never thrown.
  void _closeForModel() {
    if (_closed) return;
    _closed = true;
    _model._deciders.remove(this);
    _session.close().catchError(
      (Object e) => warnInRelease(
        'A decision session of ${_model.spec.name} did not '
        'close: $e',
      ),
    );
  }
}

/// Closes [model] as core does (a replacement, an uninstall, an engine
/// failure): its deciders' sessions first, each awaited, then the model, so
/// nothing of it still reads its files when this ends. A session that fails
/// to close is said in release builds; the model is closed anyway.
Future<void> closeDecisionModel(DecisionModel model) async {
  model._closing = true;
  try {
    // Until none is left: a createDecider that had passed its checks may
    // still add one while an earlier session closes.
    while (model._deciders.isNotEmpty) {
      final decider = model._deciders.first;
      decider._closed = true;
      model._deciders.remove(decider);
      try {
        await decider._session.close();
      } catch (e) {
        warnInRelease(
          'A decision session of ${model.spec.name} did not close: $e',
        );
      }
    }
  } finally {
    await model.close();
  }
}
