// `dart fix` golden for lib/fix_data.yaml: 0.12's FlutterEdgeAiEmbedConfig
// becomes FlutterEdgeAiEmbedderOptions. Check it with
// `dart fix --compare-to-golden test_fixes` in this package.
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';

FlutterEdgeAiEmbedConfig options() =>
    FlutterEdgeAiEmbedConfig(taskType: 'retrievalDocument');
