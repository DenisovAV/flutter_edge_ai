/// S1 (design 13): an installation pinned to the provider of the catalog it
/// was installed from.
library;

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show ModelSpec;
import 'package:flutter_edge_ai/src/catalog/model_catalog.dart'
    show ModelCatalogSource;

/// The catalog an installation was installed from: only that catalog's
/// provider runs it.
final class ProviderPin {
  const ProviderPin({required this.catalogName, required this.variantId});

  /// The catalog's name: `CatalogVariant.catalogName`, which is its
  /// provider's `ModelCatalogSource.modelCatalog.name`.
  final String catalogName;

  /// The variant installed, for messages.
  final String variantId;
}

/// A pinned installation: its id and its [ProviderPin].
typedef PinnedInstallation = ({String installationId, ProviderPin pin});

/// The provider that runs [displayName]'s model, of [claiming] (the probe
/// chain's providers that claim it, best first): the first of them when
/// [pinned] is null (an app's own install, an earlier release's), else the
/// first that is [pinned]'s catalog's own provider. Throws [StateError]
/// naming the catalog when none is: another provider never runs a pinned
/// installation. Null when nothing claims an unpinned one.
T? selectProvider<T extends Object>({
  required List<T> claiming,
  required PinnedInstallation? pinned,
  required String Function(T provider) nameOf,
  required String displayName,
}) {
  if (pinned == null) return claiming.firstOrNull;
  final (:installationId, :pin) = pinned;
  for (final provider in claiming) {
    if (provider is ModelCatalogSource &&
        (provider as ModelCatalogSource).modelCatalog.name == pin.catalogName) {
      return provider;
    }
  }
  final other = claiming.firstOrNull;
  throw StateError(
    '$displayName ($installationId) was installed from '
    "${pin.catalogName}'s catalog (${pin.variantId}) and runs only on its "
    'provider; ${other == null ? 'no registered provider' : nameOf(other)} '
    "would claim it. Add ${pin.catalogName}'s provider to "
    'FlutterEdgeAi.initialize, or uninstall the model.',
  );
}

/// The catalog pin a load of [spec] runs under (design 13): its
/// installation's, read strictly (one that cannot be read refuses the load);
/// null without one, or where install storage v2 keeps none (the web).
Future<PinnedInstallation?> pinForLoad(ModelSpec spec) async =>
    ServiceRegistry.maybeInstance?.v2Storage?.pinOf(spec, forLoad: true);
