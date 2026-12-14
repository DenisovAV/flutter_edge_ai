import 'package:flutter_edge_ai/src/decision/decider.dart'
    show DeciderQuestionType;
import 'package:flutter_edge_ai/src/decision_model/decision_model.dart';
import 'package:flutter_edge_ai/src/domain/platform_types.dart'
    show PreferredBackend;
import 'package:flutter_edge_ai/src/model_management/installation_files.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show DecisionModelSpec;
import 'package:flutter_edge_ai/src/registry/runtime_config.dart';
import 'package:meta/meta.dart' show experimental;

/// What a decision model file can do here, as its provider
/// describes it without loading it.
@experimental
final class DecisionModelDescription {
  /// [questionTypes] is copied; it is not empty, and [maxInputTokens],
  /// [maxOptions] and [maxLevels], when given, are positive. A description
  /// that lists `score` bounds its levels (`maxLevels ?? maxOptions`) at two
  /// or more. [ArgumentError] otherwise.
  DecisionModelDescription({
    required Set<DeciderQuestionType> questionTypes,
    required this.maxInputTokens,
    required Set<PreferredBackend> backends,
    this.maxOptions,
    this.maxLevels,
  }) : questionTypes = Set.unmodifiable(questionTypes),
       backends = Set.unmodifiable(backends) {
    if (this.questionTypes.isEmpty) {
      throw ArgumentError.value(questionTypes, 'questionTypes', 'is empty');
    }
    if (maxInputTokens < 1) {
      throw ArgumentError.value(maxInputTokens, 'maxInputTokens');
    }
    if (maxOptions case final n? when n < 1) {
      throw ArgumentError.value(n, 'maxOptions', 'must be at least 1');
    }
    if (maxLevels case final n? when n < 1) {
      throw ArgumentError.value(n, 'maxLevels', 'must be at least 1');
    }
    if (this.questionTypes.contains(DeciderQuestionType.score)) {
      final levels = maxLevels ?? maxOptions;
      if (levels != null && levels < 2) {
        throw ArgumentError.value(
          levels,
          maxLevels != null ? 'maxLevels' : 'maxOptions',
          'a model that answers score questions takes at least two levels',
        );
      }
    }
  }

  /// The kinds of question its deciders answer. A provider that lists
  /// `score` takes the levels from the request's options (see
  /// `DecisionSessionRequest.options`).
  final Set<DeciderQuestionType> questionTypes;

  /// The most options a choice decider takes, and a score decider's levels
  /// too when [maxLevels] is null; null for no bound. A noul decider's two
  /// answers are never counted.
  final int? maxOptions;

  /// The most levels a score decider takes; null for [maxOptions]'s bound,
  /// and for no bound when that is null too.
  final int? maxLevels;

  /// The token window the model is proven on: a longer request is refused
  /// with `DeciderInputTooLongException`, never cut.
  final int maxInputTokens;

  /// Where it runs.
  final Set<PreferredBackend> backends;
}

/// An engine package's decision model support, registered with
/// `FlutterEdgeAi.initialize(decisionModels: …)`. Selected as the other
/// roles' providers are: the claiming providers by descending [priority],
/// then registration order.
@experimental
abstract base class DecisionModelProvider {
  const DecisionModelProvider();

  /// For messages.
  String get name;

  /// Higher runs first among providers that claim a spec.
  int get priority => 0;

  /// Whether this provider runs [spec].
  bool canHandle(DecisionModelSpec spec);

  /// What [spec] can do here, without loading it; asked before any byte of
  /// an install. Throws `DeciderUnsupportedException` with the reason when
  /// the file cannot run here.
  DecisionModelDescription describe(DecisionModelSpec spec);

  /// The model of [spec], read from [files] (core's; read them only while
  /// the model is open).
  Future<DecisionModel> createModel(
    DecisionModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  );
}
