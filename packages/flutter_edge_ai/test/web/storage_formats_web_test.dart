// The install storage formats in a browser (dart2js, and dart2wasm under
// --wasm): idv1 and its golden vectors, the manifest schema, classifier and
// store, and the install-state store contract over the mocked plugin. The
// same suites run on the VM from test/core/storage/.
@TestOn('browser')
library;

import 'package:flutter_test/flutter_test.dart';

import '../core/storage/install_state_store_contract_test.dart' as contract;
import '../core/storage/installation_id_test.dart' as idv1;
import '../core/storage/installation_manifest_test.dart' as manifest;

void main() {
  group('idv1', idv1.main);
  group('manifest', manifest.main);
  group('install-state store', contract.main);
}
