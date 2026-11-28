/// A model family: what a model is, beyond its file — the language-model
/// families of [ModelType], the speech-to-text families of `SttModelType`
/// and the text-to-speech families of `TtsModelType`.
///
/// `ResolvedHfModel.family` carries one: each installer accepts only its own
/// family type and refuses another with an error. Embedders have no family
/// type yet (their backends read what they need from the file).
///
/// Implemented by core's family enums ([ModelType], `SttModelType`,
/// `TtsModelType`); an installer recognises only those.
abstract interface class ModelFamily {}

/// The language-model families.
enum ModelType implements ModelFamily {
  general,
  gemmaIt,
  gemma4, // Gemma 4 E2B/E4B with native function calling tokens
  deepSeek,

  /// ChatML Qwen with no ` /no_think` soft switch: Qwen2.5, Qwen3-2507
  /// (Instruct and Thinking), Qwen-based fine-tunes and speech models.
  qwen,

  /// The original hybrid Qwen3 (2025-04). With thinking off, core appends
  /// ` /no_think` to each text turn — the only off switch a bundle with a
  /// legacy template has.
  qwen3,

  /// Qwen3.5, 3.6 and 3.8: thinking is switched by the `enable_thinking`
  /// template argument only; the soft switch is not supported.
  qwen35,
  llama,
  hammer,
  functionGemma,
  phi,
}

enum ModelFileType {
  task, // .task files - MediaPipe handles chat templates internally
  binary, // .bin and .tflite files - require manual chat template formatting
  litertlm, // .litertlm files - LiteRT-LM applies the chat template, on every platform
  builtIn, // OS system models (Gemini Nano, Apple Foundation Models) - no file, native side owns templates
  onnx, // ORT-GenAI model dirs (genai_config.json + .onnx[+.onnx_data] + tokenizer) - flutter_edge_ai_onnx engine
  gguf, // .gguf files - a llama.cpp engine; llama.cpp applies the chat template the file carries
  pte, // .pte files - a Meta ExecuTorch program (Llama 3.2 .pte exports) - the flutter_edge_ai_executortorch engine applies the template
}
