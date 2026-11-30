import 'package:integration_test/integration_test_driver.dart';

/// `webEvidenceKey` in integration_test/registry_evidence_web.dart: the
/// registry evidence lines a web suite reports, printed here because a
/// browser's `print` never reaches the drive log.
const _evidenceKey = 'fea_evidence';

Future<void> main() => integrationDriver(
  responseDataCallback: (data) async {
    for (final line in (data?[_evidenceKey] as List?) ?? const []) {
      // ignore: avoid_print
      print(line);
    }
    await writeResponseData(data);
  },
);
