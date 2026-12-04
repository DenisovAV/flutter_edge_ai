// The options litert_embeddings_api.js hands @litertjs/core's loadAndCompile,
// through the real load path with the runtime stubbed.
//
// @litertjs/core 2.6.0 compiles WebGPU in fp16 when the device has shader-f16,
// and EmbeddingGemma 300M and Gecko then return all-NaN or all-zero vectors
// without an error (google-ai-edge/LiteRT#12554). The bundle must ask for fp32.
//
// Run: npm test (from tool/web_build)
import { register } from 'node:module';
import { test } from 'node:test';
import assert from 'node:assert/strict';

register('./loader.mjs', import.meta.url);

globalThis.window = globalThis;
globalThis.fetch = async () => ({ ok: true, arrayBuffer: async () => new ArrayBuffer(1) });
console.log = () => {};
console.warn = () => {};

let instance = 0;

const model = (accelerator) => ({
  options: { accelerator },
  isFullyAccelerated: true,
  getInputDetails: () => [{ shape: Int32Array.from([1, 256]) }],
  getOutputDetails: () => [{ shape: Int32Array.from([1, 768]) }],
});

/// Loads a fresh copy of the bundle with [compile] deciding what each
/// requested accelerator yields; returns the options of every compile.
async function compileOptionsAfter(compile) {
  globalThis.__compile = compile;
  globalThis.__compileOptions = [];
  await import(`../litert_embeddings_api.js?options=${instance++}`);
  await window.loadLiteRtEmbeddings('model.tflite', 'tokenizer.model', null);
  return globalThis.__compileOptions;
}

test('the WebGPU compile asks for fp32, not the runtime default', async () => {
  const options = await compileOptionsAfter(() => model('webgpu'));
  assert.deepEqual(options, [
    { accelerator: 'webgpu', gpuOptions: { precision: 'fp32' } },
  ]);
});

test('the WASM fallback compile carries no GPU options', async () => {
  const options = await compileOptionsAfter((accelerator) => {
    if (accelerator === 'webgpu') throw new Error('no WebGPU');
    return model('wasm');
  });
  assert.deepEqual(options, [
    { accelerator: 'webgpu', gpuOptions: { precision: 'fp32' } },
    { accelerator: 'wasm' },
  ]);
});

test('a second load asks for fp32 again', async () => {
  globalThis.__compile = () => model('webgpu');
  globalThis.__compileOptions = [];
  await import(`../litert_embeddings_api.js?options=${instance++}`);
  await window.loadLiteRtEmbeddings('a.tflite', 'tokenizer.model', null);
  await window.loadLiteRtEmbeddings('b.tflite', 'tokenizer.model', null);
  assert.deepEqual(
    globalThis.__compileOptions.map((o) => o.gpuOptions?.precision),
    ['fp32', 'fp32'],
  );
});
