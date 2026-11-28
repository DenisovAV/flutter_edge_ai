// Build/launch smoke for flutter_edge_ai + flutter_edge_ai_executortorch:
// proves the workspace packages resolve, both plugins register, and the
// ExecuTorch runtime wires up. It loads no model by itself — it reports
// provider registration and the platform's verdicts on screen.
import 'package:flutter/material.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_executortorch/flutter_edge_ai_executortorch.dart';

void main() => runApp(const SmokeApp());

class SmokeApp extends StatelessWidget {
  const SmokeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        appBar: AppBar(title: const Text('edge smoke')),
        body: FutureBuilder<String>(
          future: _probe(),
          builder: (context, snap) => Padding(
            padding: const EdgeInsets.all(16),
            child: Text(snap.data ?? 'probing…'),
          ),
        ),
      ),
    );
  }

  Future<String> _probe() async {
    final provider = ExecuTorchEngineProvider();
    final pte = InferenceModelSpec(
      name: 'llama32',
      modelSource: ModelSource.file('/models/llama32.pte'),
      modelType: ModelType.llama,
      fileType: ModelFileType.pte,
    );
    final gguf = InferenceModelSpec(
      name: 'other',
      modelSource: ModelSource.file('/models/other.gguf'),
      modelType: ModelType.general,
      fileType: ModelFileType.gguf,
    );
    final buf = StringBuffer(
      'canHandle(.pte): ${provider.canHandle(pte)}\n'
      'canHandle(.gguf): ${provider.canHandle(gguf)}\n',
    );
    try {
      await FlutterEdgeAi.initialize(inferenceEngines: [provider]);
      buf.write('initialize: ok\n');
    } catch (e) {
      buf.write('initialize: $e\n');
    }
    return buf.toString();
  }
}
