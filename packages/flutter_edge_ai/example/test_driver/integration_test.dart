import 'package:integration_test/integration_test_driver.dart';

/// `webEvidenceKey` in integration_test/registry_evidence_web.dart: the
/// registry evidence lines a web suite reports, printed here because a
/// browser's `print` never reaches the drive log.
const _evidenceKey = 'fea_evidence';

/// Prints the evidence lines also when a test failed, as
/// web_embeddings_driver.dart does: a line means that one check passed, not
/// the run (model_registry/README.md, "Evidence"). The run still fails, and
/// the response data is written either way.
Future<void> main() => integrationDriver(
  writeResponseOnFailure: true,
  responseDataCallback: (data) async {
    for (final line in (data?[_evidenceKey] as List?) ?? const []) {
      // ignore: avoid_print
      print(line);
    }
    await writeResponseData(data);
  },
);
