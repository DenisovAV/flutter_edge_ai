// The models of the install storage downgrade harness: their sources and
// file names, the same on both sides.

/// Installed by 2.8.0 in step 1, one per role 2.8 has.
abstract final class Pre {
  static const inference = 'https://old.example/pre_m.task';
  static const inferenceFile = 'pre_m.task';

  static const embeddingModel = 'https://old.example/pre_e.tflite';
  static const embeddingTokenizer = 'https://old.example/pre_e.json';

  /// The tokenizer is recorded under the model's name.
  static const embeddingFiles = ['pre_e.tflite', 'pre_e__pre_e.json'];

  static const sttModel = 'https://old.example/pre_s.tflite';
  static const sttTokenizer = 'https://old.example/pre_s.json';
  static const sttFiles = ['pre_s.tflite', 'pre_s__pre_s.json'];

  /// A Matcha voice.
  static const ttsBase = 'https://old.example/matcha/';
}

/// Installed by 2.9.0 in step 2, one per role 2.9 has.
abstract final class New {
  static const inference = 'https://new.example/new_m.task';
  static const inferenceFile = 'new_m.task';

  static const embeddingModel = 'https://new.example/new_e.tflite';
  static const embeddingTokenizer = 'https://new.example/new_e.json';

  /// The tokenizer is recorded under the model's name.
  static const embeddingFiles = ['new_e.tflite', 'new_e__new_e.json'];

  static const sttModel = 'https://new.example/new_s.tflite';
  static const sttTokenizer = 'https://new.example/new_s.json';
  static const sttFiles = ['new_s.tflite', 'new_s__new_s.json'];

  /// A Qwen3 voice: no file name in common with the Matcha one.
  static const ttsBase = 'https://new.example/qwen3/';

  static const decision = 'https://new.example/new_d.litertlm';
  static const decisionFile = 'new_d.litertlm';

  static const imageGen = 'https://new.example/sd/new_g.gguf';
  static const imageGenFile = 'new_g.gguf';

  static const customName = 'new_c';
  static const custom = 'https://new.example/new_c.tflite';
  static const customFile = 'new_c.tflite';
}
