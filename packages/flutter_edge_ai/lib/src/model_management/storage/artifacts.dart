/// Where an installation's bytes are, and whether they are still there
/// (design 4.2, 5.1).
library;

import 'package:flutter_edge_ai/src/domain/model_source.dart';

/// What a probe of an artifact found.
enum ArtifactPresence {
  present,
  absent,

  /// The probe cannot tell (an iOS bundle resource, a web location this
  /// release does not open). Counts as present: nothing is ever dropped or
  /// deleted on doubt.
  unknown,
}

/// The artifact key of a file an installation of the four old roles uses,
/// which still sits where 2.8 put it (adopted in place).
abstract interface class ArtifactLocator {
  String locate({
    required String installationId,
    required String path,
    required ModelSource source,
  });
}

/// The bytes behind artifact keys. In 2.9.0's first PR only [probe] and
/// [settle] are used; deletion joins in PR 2b.
abstract interface class ArtifactBytes {
  /// Makes the bytes of [key] as durable as this implementation promises. A
  /// no-op under Q15 A.
  Future<void> settle(String key);

  Future<ArtifactPresence> probe(String key);
}
