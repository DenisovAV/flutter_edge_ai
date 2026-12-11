/// S1 (design 13): an installation pinned to the provider of the catalog it
/// was installed from.
library;

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/catalog/model_catalog.dart'
    show CatalogVariant, ModelCatalogSource;
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/decision_model/decision_model_registry.dart';
import 'package:flutter_edge_ai/src/image_gen/image_generator_registry.dart';
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_edge_ai/src/registry/engine_registry.dart';
import 'package:flutter_edge_ai/src/registry/stt_registry.dart';
import 'package:flutter_edge_ai/src/registry/tts_registry.dart';

/// The catalog an installation was installed from (design 13), as its
/// manifest records it: the catalog's [name] (`CatalogVariant.catalogName`,
/// which is its provider's `ModelCatalogSource.modelCatalog.name`) and the
/// [variant] installed. Only that catalog's provider runs it.
typedef CatalogPin = ({String name, String variant});

/// A pinned installation: its id and its [CatalogPin].
typedef PinnedInstallation = ({String installationId, CatalogPin pin});

/// The pin a `fromCatalog` install of [variant] is about to write, for the
/// checks that run before it exists (its id stands in for the
/// installation's).
PinnedInstallation catalogPinOf(CatalogVariant variant) => (
  installationId: variant.id,
  pin: (name: variant.catalogName, variant: variant.id),
);

/// The provider that runs [displayName]'s model, of [claiming] (the probe
/// chain's providers that claim it, best first): the first of them when
/// [pinned] is null (an app's own install, an earlier release's), else the
/// first that is [pinned]'s catalog's own provider. Throws [StateError]
/// naming the catalog when none is: another provider never runs a pinned
/// installation; the message tells a catalog provider that is not in
/// [registered] (every registered provider of the role) from one that is
/// and declines the model. Null when nothing claims an unpinned one.
T? selectProvider<T extends Object>({
  required List<T> claiming,
  required List<T> registered,
  required PinnedInstallation? pinned,
  required String Function(T provider) nameOf,
  required String displayName,
}) {
  if (pinned == null) return claiming.firstOrNull;
  final (:installationId, :pin) = pinned;
  bool ofCatalog(T provider) =>
      provider is ModelCatalogSource &&
      (provider as ModelCatalogSource).modelCatalog.name == pin.name;
  for (final provider in claiming) {
    if (ofCatalog(provider)) return provider;
  }
  final declining = registered.where(ofCatalog).firstOrNull;
  throw StateError(
    '$displayName ($installationId) was installed from '
    "${pin.name}'s catalog (${pin.variant}) and runs only on its "
    'provider, ${declining == null ? 'which is not registered: add it to '
              'FlutterEdgeAi.initialize, or uninstall the model.' : '${nameOf(declining)}, which declines it (its canHandle is '
              'false here): it cannot run on another provider; uninstall the '
              'model, or install one it runs.'}',
  );
}

/// The catalog pin a load of [spec] runs under (design 13): its
/// installation's, read strictly (one that cannot be read refuses the load);
/// null without one, or where install storage v2 keeps none (the web).
Future<PinnedInstallation?> pinForLoad(ModelSpec spec) async =>
    ServiceRegistry.maybeInstance?.v2Storage?.pinOf(spec, forLoad: true);

/// Notes that [provider] built the model its role's cache now holds for
/// [spec]'s files: called after the build, never for a model the cache
/// reused, nor for `openModel`'s caller-owned one.
void noteLoadedBy(ModelSpec spec, Object provider) =>
    _loadedBy[_loadKey(spec)] = provider;

/// The provider [noteLoadedBy] last noted for [spec]'s files, or null: a
/// re-pin then cannot tell that the cached model's provider stays, and
/// closes it. Read from the build, never from today's registry, which a
/// later `initialize` may have added to.
Object? providerThatLoaded(ModelSpec spec) => _loadedBy[_loadKey(spec)];

final _loadedBy = <String, Object>{};

/// Forgets every provider [noteLoadedBy] noted: at `dispose`, which closes
/// the models and drops the providers.
void forgetLoadedProviders() => _loadedBy.clear();

/// A role's files name its installation; a model that reads none, its name.
String _loadKey(ModelSpec spec) {
  final names = [for (final f in spec.files) f.filename]..sort();
  return '${spec.runtimeType}|'
      '${names.isEmpty ? spec.name : names.join('\u0000')}';
}

/// The providers that claim [spec], best first, from its role's registry.
List<Object> claimingProviders(ModelSpec spec) => switch (spec) {
  final InferenceModelSpec s => EngineRegistry.instance.claiming(s),
  final EmbeddingModelSpec s => EmbeddingRegistry.instance.claiming(s),
  final SttModelSpec s => SttRegistry.instance.claiming(s),
  final TtsModelSpec s => TtsRegistry.instance.claiming(s),
  final DecisionModelSpec s => DecisionModelRegistry.instance.claiming(s),
  final ImageGenModelSpec s => ImageGeneratorRegistry.instance.claiming(s),
  _ => throw ArgumentError.value(
    spec.runtimeType,
    'spec',
    'is no role with a provider registry',
  ),
};

/// Every registered provider of [spec]'s role.
List<Object> registeredProviders(ModelSpec spec) => switch (spec) {
  InferenceModelSpec() => EngineRegistry.instance.registered,
  EmbeddingModelSpec() => EmbeddingRegistry.instance.registered,
  SttModelSpec() => SttRegistry.instance.registered,
  TtsModelSpec() => TtsRegistry.instance.registered,
  DecisionModelSpec() => DecisionModelRegistry.instance.registered,
  ImageGenModelSpec() => ImageGeneratorRegistry.instance.registered,
  _ => throw ArgumentError.value(
    spec.runtimeType,
    'spec',
    'is no role with a provider registry',
  ),
};

/// The provider that runs [spec] under [pinned] (none: its role's first
/// claiming one), or null when none does (its catalog's is not registered).
Object? providerUnderPin(ModelSpec spec, PinnedInstallation? pinned) {
  try {
    return selectProvider<Object>(
      claiming: claimingProviders(spec),
      registered: registeredProviders(spec),
      pinned: pinned,
      nameOf: (p) => '$p',
      displayName: spec.name,
    );
  } on StateError {
    return null;
  }
}
