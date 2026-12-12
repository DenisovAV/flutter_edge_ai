// The facts the model registry reads from a model file's own bytes: the NPU
// each compiled model targets (the compiler's stamp), and for a `.litertlm`
// the context its LlmMetadata sets, the KV-cache length its prefill/decode
// graph is built for, and its sections. It runs this package's readers, so the
// registry and the loader cannot disagree about a file.
//
// The readers touch only the container header, the LlmMetadata section and a
// few hundred bytes per compiled model, so the file is read over HTTP range
// requests: no multi-gigabyte download. A `.tflite` file is one model, and
// only its stamp is read.
//
// Skipped unless INSPECT_FILES names a JSON list of
// {"sha256", "url", "size"}; writes <INSPECT_OUT>/<sha256>.json for each
// (INSPECT_FORCE=1 rewrites existing ones). A
// gated repository needs HF_TOKEN, which is sent only to huggingface.co.
//
//   cd packages/litertlm_dart
//   INSPECT_FILES=/tmp/files.json INSPECT_OUT=../../model_registry/derived \
//     dart test test/catalog/inspect_bundle_test.dart

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:litertlm_dart/src/bundle/litertlm_bundle_info.dart';
import 'package:litertlm_dart/src/bundle/litertlm_npu_target.dart';
import 'package:litertlm_dart/src/bundle/litertlm_bundle_sampler.dart'
    show llmMetadataRange;
import 'package:test/test.dart';

import '../litertlm_container_fixture.dart';

void main() {
  group('decode KV-cache length', () {
    test('a hybrid model: the convolution state is not the KV cache', () async {
      // LFM2.5-230M-Base_Qualcomm_SM8850 (litert-community/LFM2.5-230M-Base
      // 8ee5de5f): its decode inputs in the file's order. The convolution
      // state's width is the hidden size, 1024; the cache holds 2048.
      final caches = await _cacheInputsOf({
        'decode': {
          'kv_cache_c_0': [1, 2, 1024],
          'kv_cache_c_1': [1, 2, 1024],
          'kv_cache_k_2': [1, 8, 2048, 64],
          'kv_cache_v_2': [1, 8, 64, 2048],
          'kv_cache_c_3': [1, 2, 1024],
          'kv_cache_k_4': [1, 8, 2048, 64],
          'kv_cache_v_4': [1, 8, 64, 2048],
        },
      });
      expect(_kvCacheLength(caches), 2048);
      expect((caches['decode']! as Map).keys, [
        'kv_cache_k_2',
        'kv_cache_v_2',
        'kv_cache_k_4',
        'kv_cache_v_4',
      ]);
    });

    test('state named other than LiteRT-LM\'s linear prefixes', () async {
      // Qwen3.5-2B_int8 (litert-community/Qwen3.5-2B ab919e9d) names its
      // linear-attention state kv_cache_lc_/kv_cache_lr_; its cache holds
      // 4096. Here the state comes first.
      final caches = await _cacheInputsOf({
        'decode': {
          'kv_cache_lc_0': [1, 6144, 4],
          'kv_cache_lr_0': [1, 16, 128, 128],
          'kv_cache_k_3': [1, 2, 4096, 256],
          'kv_cache_v_3': [1, 2, 256, 4096],
        },
      });
      expect(_kvCacheLength(caches), 4096);
    });

    test('sliding-window layers: the global cache is the largest', () async {
      // LFM3-1.7B-Base_Qualcomm_SM8850 alternates 2048- and 256-entry
      // caches; here a 256-entry layer comes first.
      final caches = await _cacheInputsOf({
        'decode': {
          'kv_cache_k_4': [1, 4, 256, 128],
          'kv_cache_v_4': [1, 4, 128, 256],
          'kv_cache_k_2': [1, 4, 2048, 128],
          'kv_cache_v_2': [1, 4, 128, 2048],
        },
      });
      expect(_kvCacheLength(caches), 2048);
    });

    test('a transformer: every layer the same length', () async {
      final caches = await _cacheInputsOf({
        'prefill_128': {
          'kv_cache_k_0': [1, 1, 1280, 256],
          'kv_cache_v_0': [1, 1, 256, 1280],
        },
        'decode': {
          'kv_cache_k_0': [1, 1, 1280, 256],
          'kv_cache_v_0': [1, 1, 256, 1280],
          'kv_cache_k_1': [1, 1, 1280, 256],
          'kv_cache_v_1': [1, 1, 256, 1280],
        },
      });
      expect(_kvCacheLength(caches), 1280);
    });

    test('only state inputs, no length', () async {
      final caches = await _cacheInputsOf({
        'decode': {
          'kv_cache_c_0': [1, 2, 1024],
          'kv_cache_r_0': [1, 16, 128, 128],
        },
      });
      expect(_kvCacheLength(caches), isNull);
      expect(_kvCacheMagicDimension(caches), isNull);
    });

    test('a KV-cache input with no shape is skipped', () async {
      final caches = await _cacheInputsOf({
        'decode': {
          'kv_cache_k_0': <int>[],
          'kv_cache_k_1': [1, 1, 1280, 256],
          'kv_cache_v_1': [1, 1, 256, 1280],
        },
      });
      expect(_kvCacheLength(caches), 1280);
    });

    test('a magic dimension is not a length', () async {
      // Qwen3.5-0.8B_mixed48_h1024 (litert-community/Qwen3.5-0.8B 7c656dc9):
      // 32771 is litert-torch's prime placeholder, which LiteRT-LM resizes at
      // load to the context asked for.
      final caches = await _cacheInputsOf({
        'decode': {
          'kv_cache_c_0': [1, 3, 6144],
          'kv_cache_k_3': [1, 2, 32771, 256],
          'kv_cache_v_3': [1, 2, 256, 32771],
        },
      });
      expect(_kvCacheLength(caches), isNull);
      expect(_kvCacheMagicDimension(caches), 32771);
    });

    test('a prime below 11 or a composite length is a length', () async {
      final caches = await _cacheInputsOf({
        'decode': {
          'kv_cache_k_0': [1, 1, 4095, 7],
          'kv_cache_v_0': [1, 1, 7, 4095],
        },
      });
      expect(_kvCacheLength(caches), 4095);
      expect(_kvCacheMagicDimension(caches), isNull);
    });

    test('no decode signature, no length', () async {
      final caches = await _cacheInputsOf({
        'prefill_128': {
          'kv_cache_k_0': [1, 1, 1280, 256],
        },
      });
      expect(_kvCacheLength(caches), isNull);
    });
  });

  final listing = Platform.environment['INSPECT_FILES'];
  final out = Platform.environment['INSPECT_OUT'];
  // Re-read files that already have facts (after the facts grow a field).
  final force = Platform.environment['INSPECT_FORCE'] == '1';

  test(
    'inspect .litertlm bundles over HTTP',
    () async {
      final files = (jsonDecode(File(listing!).readAsStringSync()) as List)
          .cast<Map<String, Object?>>();
      final client = HttpClient()..autoUncompress = false;
      try {
        for (final f in files) {
          final sha = f['sha256']! as String;
          final target = File('$out/$sha.json');
          if (target.existsSync() && !force) continue;
          final remote = await _RemoteFile.open(
            client,
            Uri.parse(f['url']! as String),
            f['size']! as int,
          );
          Map<String, Object?> facts;
          try {
            facts = (f['url']! as String).endsWith('.tflite')
                ? await _inspectTflite(remote)
                : await _inspect(remote, f['url']! as String);
          } on LiteRtLmBundleException catch (e) {
            // A fact about the file, recorded for the registry to act on.
            final head = await remote.readAt(0, 16);
            facts = {
              'size': f['size'],
              'problem': e.problem.name,
              'message': e.message,
              'first_bytes_hex': [
                for (final b in head) b.toRadixString(16).padLeft(2, '0'),
              ].join(),
            };
          }
          target
            ..createSync(recursive: true)
            ..writeAsStringSync(
              '${const JsonEncoder.withIndent('  ').convert(facts)}\n',
            );
          // ignore: avoid_print
          print('$sha ${remote.fetched} bytes fetched ${f['url']}');
        }
      } finally {
        client.close(force: true);
      }
    },
    skip: listing == null || out == null
        ? 'set INSPECT_FILES and INSPECT_OUT to inspect bundles'
        : false,
    timeout: const Timeout(Duration(minutes: 30)),
  );
}

Future<Map<String, Object?>> _inspect(_RemoteFile file, String url) async {
  final length = await file.length();
  final preamble = await file.readAt(0, 32);
  final version = litertlmContainerVersion(preamble, path: url);
  final view = ByteData.sublistView(preamble);
  final headerEnd = view.getUint32(24, Endian.little);
  final header = await file.readAt(32, headerEnd - 32);
  final sections = parseLitertlmHeader(
    header,
    version: version,
    fileLength: length,
    path: url,
  ).sections;
  final stamps = await readLiteRtLmSectionStamps(file, length, [
    for (final s in sections)
      if (s.dataType == 'TFLiteModel') (s.begin, s.end),
  ]);
  final info = parseLitertlmHeader(
    header,
    version: version,
    fileLength: length,
    npuTargets: stamps,
    path: url,
  );
  int? maxNumTokens;
  final metadata = llmMetadataRange(header);
  if (metadata != null) {
    final (begin, end) = metadata;
    maxNumTokens = _int32Field(await file.readAt(begin, end - begin), 5);
  }
  final targets = {
    for (final s in info.sections)
      if (s.npuTarget case final t?) '${t.vendor}/${t.soc}',
  };
  // The KV-cache inputs of the prefill/decode graph: an NPU build is compiled
  // for one cache length, and its shape is where that length is written.
  final signatures = <String, Object?>{};
  for (final s in info.sections) {
    if (s.dataType != 'TFLiteModel' ||
        s.modelType != 'tf_lite_prefill_decode') {
      continue;
    }
    signatures.addAll(await _cacheInputs(_Fb(file.readAt, s.begin)));
  }
  return {
    'container_version': '${version.major}.${version.minor}.${version.patch}',
    'size': length,
    'npu_target': targets.isEmpty ? null : targets.single,
    'llm_metadata_max_num_tokens': maxNumTokens,
    // A magic dimension is recorded as such, with no length.
    if (_kvCacheMagicDimension(signatures) case final magic?) ...{
      'kv_cache_length': null,
      'kv_cache_magic_dimension': magic,
    } else
      'kv_cache_length': ?_kvCacheLength(signatures),
    // The first two KV-cache inputs of each signature, as a sample.
    if (signatures.isNotEmpty)
      'prefill_decode_signatures': {
        for (final MapEntry(:key, :value) in signatures.entries)
          key: Map.fromEntries(
            (value! as Map<String, Object?>).entries.take(2),
          ),
      },
    'system_metadata': info.systemMetadata,
    'sections': [
      for (final s in info.sections)
        {
          'data_type': s.dataType,
          'model_type': ?s.modelType,
          'backend_constraint': ?s.backendConstraint,
          'length': s.length,
          'npu_target': ?(s.npuTarget == null
              ? null
              : '${s.npuTarget!.vendor}/${s.npuTarget!.soc}'),
          if (s.items.isNotEmpty) 'items': s.items,
        },
    ],
  };
}

/// The stamp of a `.tflite` file: the whole file is one TFLite model.
Future<Map<String, Object?>> _inspectTflite(_RemoteFile file) async {
  final length = await file.length();
  final stamps = await readLiteRtLmSectionStamps(file, length, [(0, length)]);
  final target = stamps.values.single;
  return {
    'size': length,
    'npu_target': target == null ? null : '${target.vendor}/${target.soc}',
  };
}

/// The largest dimension over the `decode` signature's KV-cache inputs
/// (`[1, kv heads, length, head dim]`, or with the last two swapped), over
/// every layer: a sliding-window layer keeps a shorter (ring-buffer) cache,
/// so the global one is the largest. An input with no shape is skipped; null
/// when there is no KV-cache input with one.
int? _kvCacheLargestDimension(Map<String, Object?> signatures) {
  final decode = signatures['decode'];
  if (decode is! Map) return null;
  final dimensions = [
    for (final shape in decode.values) ...(shape as List).cast<int>(),
  ];
  return dimensions.isEmpty ? null : dimensions.reduce((a, b) => a > b ? a : b);
}

/// The static KV-cache length the decode graph is compiled for, which an NPU
/// build cannot change; null when there is none, or when the graph carries a
/// magic dimension instead ([_kvCacheMagicDimension]).
///
/// This is our rule, not LiteRT-LM's. LiteRT-LM v0.20.1's NPU executor
/// (`DetermineMaxSequenceLengthStaticModel`) reads a length from the graph
/// only when `LlmMetadata.max_num_tokens` is unset, caps it by the settings'
/// `max_num_tokens`, reads the resolved prefill signature rather than decode,
/// and also takes the convolution state (`kv_cache_c_`) into its maximum.
/// Here the state is left out: its width is the model's hidden size, not a
/// number of positions, and on LFM2.5-230M it is 1024 against a 2048-entry
/// cache. The registry compares this length with `fixed_max_tokens`.
int? _kvCacheLength(Map<String, Object?> signatures) {
  final largest = _kvCacheLargestDimension(signatures);
  return largest == null || _isMagicNumber(largest) ? null : largest;
}

/// The magic dimension of the decode graph's KV cache: litert-torch exports a
/// CPU/GPU graph with a prime placeholder (32003, 32771, 4099), and LiteRT-LM
/// resizes it at load to the context asked for (`magic_number_configs_helper`,
/// v0.20.1), so it is no cache length. Null when the graph has none.
int? _kvCacheMagicDimension(Map<String, Object?> signatures) {
  final largest = _kvCacheLargestDimension(signatures);
  return largest != null && _isMagicNumber(largest) ? largest : null;
}

/// LiteRT-LM's `IsMagicNumber` (v0.20.1): a prime greater than 10.
bool _isMagicNumber(int number) {
  if (number < 11 || number.isEven) return false;
  for (var i = 3; i * i <= number; i += 2) {
    if (number % i == 0) return false;
  }
  return true;
}

/// The input name prefixes of the attention KV cache, as LiteRT-LM names
/// them (`kKvCacheKRootName`, `kKvCacheVRootName`). Unlike its NPU executor's
/// length rule, a hybrid model's state inputs (`kv_cache_c_`, `kv_cache_r_`,
/// Qwen3.5's `kv_cache_lc_`, `kv_cache_lr_`) are left out: they have no
/// position axis, so their widths are not a length.
const _kvCachePrefixes = ['kv_cache_k_', 'kv_cache_v_'];

/// Per signature of a TFLite model: its KV-cache inputs and their shapes,
/// `{signature: {input name: shape}}`.
Future<Map<String, Object?>> _cacheInputs(_Fb fb) async {
  final root = await fb.root();
  final subgraphs = await fb.vector(root, 2); // Model.subgraphs
  final signatureDefs = await fb.vector(root, 7); // Model.signature_defs
  if (subgraphs == null || signatureDefs == null) return const {};
  final result = <String, Object?>{};
  for (var i = 0; i < await fb.length(signatureDefs); i++) {
    final signature = await fb.element(signatureDefs, i);
    final key = await fb.string(signature, 2) ?? 'signature$i'; // signature_key
    final subgraphIndex = await fb.scalarU32(signature, 4); // subgraph_index
    final subgraph = await fb.element(subgraphs, subgraphIndex);
    final tensors = await fb.vector(subgraph, 0); // SubGraph.tensors
    final inputs = await fb.vector(signature, 0); // SignatureDef.inputs
    if (tensors == null || inputs == null) continue;
    final caches = <String, Object?>{};
    for (var j = 0; j < await fb.length(inputs); j++) {
      final input = await fb.element(inputs, j);
      final name = await fb.string(input, 0) ?? ''; // TensorMap.name
      if (!_kvCachePrefixes.any(name.startsWith)) continue;
      final tensor = await fb.element(tensors, await fb.scalarU32(input, 1));
      final shape = await fb.vector(tensor, 0); // Tensor.shape
      caches[name] = [
        if (shape != null)
          for (var k = 0; k < await fb.length(shape); k++)
            await fb.i32(shape + 4 + 4 * k),
      ];
    }
    result[key] = caches;
  }
  return result;
}

/// A flatbuffer read through [_read] (a [_RemoteFile]'s `readAt`, or bytes in
/// memory in the tests), rooted at [_base].
final class _Fb {
  _Fb(this._read, this._base);

  final Future<Uint8List> Function(int position, int count) _read;
  final int _base;

  Future<int> _u32(int at) async =>
      ByteData.sublistView(await _read(at, 4)).getUint32(0, Endian.little);
  Future<int> i32(int at) async =>
      ByteData.sublistView(await _read(at, 4)).getInt32(0, Endian.little);
  Future<int> _u16(int at) async =>
      ByteData.sublistView(await _read(at, 2)).getUint16(0, Endian.little);

  Future<int> root() async => _base + await _u32(_base);

  Future<int?> _field(int table, int index) async {
    final vtable = table - await i32(table);
    final vtableSize = await _u16(vtable);
    final slot = 4 + 2 * index;
    if (slot >= vtableSize) return null;
    final offset = await _u16(vtable + slot);
    return offset == 0 ? null : table + offset;
  }

  Future<int?> vector(int table, int index) async {
    final at = await _field(table, index);
    return at == null ? null : at + await _u32(at);
  }

  Future<int> length(int vector) => _u32(vector);

  Future<int> element(int vector, int i) async {
    final at = vector + 4 + 4 * i;
    return at + await _u32(at);
  }

  Future<String?> string(int table, int index) async {
    final at = await vector(table, index);
    if (at == null) return null;
    return utf8.decode(await _read(at + 4, await _u32(at)));
  }

  Future<int> scalarU32(int table, int index) async {
    final at = await _field(table, index);
    return at == null ? 0 : _u32(at);
  }
}

/// Field [number] of a serialized proto message as a varint, or null when the
/// message does not set it (proto3 omits a zero).
int? _int32Field(Uint8List message, int number) {
  var i = 0;
  int varint() {
    var result = 0;
    var shift = 0;
    while (true) {
      final b = message[i++];
      result |= (b & 0x7f) << shift;
      if (b & 0x80 == 0) return result;
      shift += 7;
    }
  }

  while (i < message.length) {
    final key = varint();
    final field = key >> 3;
    switch (key & 7) {
      case 0:
        final value = varint();
        if (field == number) return value;
      case 1:
        i += 8;
      case 2:
        // Not `i += varint()`: that reads `i` before varint() advances it.
        final length = varint();
        i += length;
      case 5:
        i += 4;
      default:
        throw FormatException('wire type ${key & 7} in LlmMetadata');
    }
  }
  return null;
}

/// A remote file read by HTTP range requests, cached in 64 KB blocks. Only the
/// methods the readers call are implemented.
final class _RemoteFile implements RandomAccessFile {
  _RemoteFile._(this._client, this._url, this._length);

  static Future<_RemoteFile> open(HttpClient client, Uri url, int size) async {
    // Resolve the Hugging Face redirects with the token, if any. The first URL
    // off huggingface.co is a signed CDN URL: it is used as it is, with no
    // token and no HEAD of its own.
    var current = url;
    for (var hops = 0; hops < 5; hops++) {
      if (current.host != 'huggingface.co') {
        return _RemoteFile._(client, current, size);
      }
      final request = await client.headUrl(current);
      request.followRedirects = false;
      final token = Platform.environment['HF_TOKEN'];
      if (token != null) request.headers.set('Authorization', 'Bearer $token');
      final response = await request.close();
      await response.drain<void>();
      if (response.isRedirect) {
        current = current.resolve(response.headers.value('location')!);
        continue;
      }
      if (response.statusCode != 200) {
        throw HttpException('HEAD ${response.statusCode}', uri: current);
      }
      return _RemoteFile._(client, current, size);
    }
    throw HttpException('too many redirects', uri: url);
  }

  static const _block = 64 * 1024;

  final HttpClient _client;
  final Uri _url;
  final int _length;
  final _blocks = <int, Uint8List>{};
  int _position = 0;
  int fetched = 0;

  Future<Uint8List> _blockAt(int index) async {
    final cached = _blocks[index];
    if (cached != null) return cached;
    final start = index * _block;
    final end = (start + _block < _length ? start + _block : _length) - 1;
    final request = await _client.getUrl(_url);
    if (_url.host == 'huggingface.co') {
      final token = Platform.environment['HF_TOKEN'];
      if (token != null) request.headers.set('Authorization', 'Bearer $token');
    }
    request.headers.set('Range', 'bytes=$start-$end');
    final response = await request.close();
    if (response.statusCode != 206) {
      await response.drain<void>();
      throw HttpException(
        'range $start-$end: ${response.statusCode}',
        uri: _url,
      );
    }
    final builder = BytesBuilder(copy: false);
    await response.forEach(builder.add);
    final bytes = builder.takeBytes();
    if (bytes.length != end - start + 1) {
      throw HttpException(
        'range $start-$end: ${bytes.length} bytes',
        uri: _url,
      );
    }
    fetched += bytes.length;
    return _blocks[index] = bytes;
  }

  Future<Uint8List> readAt(int position, int count) async {
    final end = position + count > _length ? _length : position + count;
    final out = BytesBuilder(copy: false);
    for (var at = position; at < end;) {
      final index = at ~/ _block;
      final block = await _blockAt(index);
      final offset = at - index * _block;
      final take = (end - at) < (block.length - offset)
          ? end - at
          : block.length - offset;
      out.add(Uint8List.sublistView(block, offset, offset + take));
      at += take;
    }
    return out.takeBytes();
  }

  @override
  Future<int> length() async => _length;

  @override
  Future<int> position() async => _position;

  @override
  Future<RandomAccessFile> setPosition(int position) async {
    _position = position;
    return this;
  }

  @override
  Future<Uint8List> read(int count) async {
    final bytes = await readAt(_position, count);
    _position += bytes.length;
    return bytes;
  }

  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) async {
    final bytes = await read((end ?? buffer.length) - start);
    buffer.setRange(start, start + bytes.length, bytes);
    return bytes.length;
  }

  @override
  Future<void> close() async {}

  @override
  String get path => _url.toString();

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'RemoteFile does not implement ${invocation.memberName}',
  );
}

/// [_cacheInputs] of a TFLite model whose signatures each have their own
/// subgraph holding one tensor per input, of the given shape:
/// `{signature: {input name: shape}}`.
Future<Map<String, Object?>> _cacheInputsOf(
  Map<String, Map<String, List<int>>> signatures,
) {
  final keys = signatures.keys.toList();
  final model = buildFlatBuffer(
    FbTable({
      0: FbU32(3), // Model.version
      2: FbTables([
        for (final key in keys)
          FbTable({
            0: FbTables([
              for (final shape in signatures[key]!.values)
                FbTable({0: FbInt32s(shape)}), // Tensor.shape
            ]),
          }),
      ]),
      7: FbTables([
        for (var i = 0; i < keys.length; i++)
          FbTable({
            0: FbTables([
              for (final (j, name) in signatures[keys[i]]!.keys.indexed)
                FbTable({0: FbString(name), 1: FbU32(j)}), // TensorMap
            ]),
            2: FbString(keys[i]), // signature_key
            4: FbU32(i), // subgraph_index
          }),
      ]),
    }),
  );
  return _cacheInputs(
    _Fb(
      (position, count) async => Uint8List.sublistView(
        model,
        position,
        position + count > model.length ? model.length : position + count,
      ),
      0,
    ),
  );
}
