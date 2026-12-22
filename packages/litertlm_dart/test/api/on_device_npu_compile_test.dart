// The one rule for a generic bundle on the NPU (NVIDIA TensorRT-RTX compiles
// it on the device), shared by Engine.create and flutter_edge_ai_litertlm's
// candidate list: when it applies, and what the host answers.
import 'dart:io';

import 'package:litertlm_dart/internal_io.dart';
import 'package:litertlm_dart/src/api/engine.dart'
    show liteRtLmGenericBundleOnNpu;
import 'package:test/test.dart';

import '../litertlm_container_fixture.dart';

class _Host implements LiteRtLmNpuHost {
  _Host(this.abi, {this.stackCheck = const NpuStackCheck.bundled()});

  @override
  final String abi;

  final NpuStackCheck stackCheck;
  final asked = <NpuStack>[];

  @override
  String get operatingSystem => abi.split('_').first;

  @override
  Future<NpuStackCheck> stack(NpuStack vendor) async {
    asked.add(vendor);
    return stackCheck;
  }

  @override
  String? unreachable(NpuStack vendor) => null;

  @override
  Future<String> prepareDispatchDir(NpuStack vendor) async => '/dispatch';
}

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('on_device_'));
  tearDown(() => root.deleteSync(recursive: true));

  Future<BundleInfo> bundle({
    (String, String)? stamp,
    (String, String)? visionStamp,
    bool truncated = false,
  }) async {
    final file = File('${root.path}/m.litertlm')
      ..writeAsBytesSync(
        litertlmContainer([
          (
            type: sectionTfliteModel,
            modelType: 'tf_lite_prefill_decode',
            bytes: tfliteModel({
              if (stamp != null) 'LiteRtStamp': liteRtStamp(stamp.$1, stamp.$2),
            }),
          ),
          if (visionStamp != null)
            (
              type: sectionTfliteModel,
              modelType: 'tf_lite_vision_encoder',
              bytes: tfliteModel({
                'LiteRtStamp': liteRtStamp(visionStamp.$1, visionStamp.$2),
              }),
            ),
        ]),
      );
    if (truncated) {
      final bytes = file.readAsBytesSync();
      file.writeAsBytesSync(bytes.sublist(0, bytes.length - 64));
    }
    return readBundleInfo(file.path);
  }

  test('applies to a generic bundle asked on the NPU of a host where a '
      'vendor compiles on the device; nowhere else', () async {
    final generic = await bundle();
    final compiled = await bundle(stamp: ('Qualcomm', 'SM8750'));
    expect(
      liteRtLmGenericBundleOnNpu(
        backend: BackendKind.npu,
        bundle: generic,
        loadNpuTarget: null,
        abi: 'linux_x64',
      ),
      isTrue,
    );
    for (final (backend, info, abi) in [
      (BackendKind.gpu, generic, 'linux_x64'),
      (null, generic, 'windows_x64'),
      (BackendKind.npu, compiled, 'linux_x64'),
      (BackendKind.npu, null, 'linux_x64'),
      (BackendKind.npu, generic, 'android_arm64'),
      (BackendKind.npu, generic, 'macos_arm64'),
    ]) {
      expect(
        liteRtLmGenericBundleOnNpu(
          backend: backend,
          bundle: info,
          loadNpuTarget: null,
          abi: abi,
        ),
        isFalse,
        reason: '$backend $abi',
      );
    }
    // An encoder compiled for an NPU decides the vendor instead.
    expect(
      liteRtLmGenericBundleOnNpu(
        backend: BackendKind.npu,
        bundle: generic,
        loadNpuTarget: const NpuStamp(vendor: 'NVIDIA', soc: 'tensorrt-rtx'),
        abi: 'linux_x64',
      ),
      isFalse,
    );
  });

  test('liteRtLmOnDeviceNpuCompile: reachable with the stack, else the '
      'reason; null where the rule does not apply', () async {
    final generic = await bundle();
    final ok = _Host('linux_x64');
    expect(
      await liteRtLmOnDeviceNpuCompile(
        path: '${root.path}/m.litertlm',
        bundle: generic,
        backend: BackendKind.npu,
        supportImage: false,
        supportAudio: false,
        host: ok,
      ),
      (reachable: true, reason: ''),
    );
    expect(ok.asked, [NpuStack.nvidiaTensorRtRtx]);

    const missing = 'this app was built without the NVIDIA TensorRT-RTX stack';
    final refused = await liteRtLmOnDeviceNpuCompile(
      path: '${root.path}/m.litertlm',
      bundle: generic,
      backend: BackendKind.npu,
      supportImage: false,
      supportAudio: false,
      host: _Host(
        'windows_x64',
        stackCheck: const NpuStackCheck.missing(missing),
      ),
    );
    expect(refused?.reachable, isFalse);
    expect(refused?.reason, contains(missing));

    // An incomplete download asks nothing: the plan keeps its own message.
    final incomplete = await bundle(truncated: true);
    expect(incomplete.isComplete, isFalse);
    final asked = _Host('linux_x64');
    expect(
      await liteRtLmOnDeviceNpuCompile(
        path: '${root.path}/m.litertlm',
        bundle: incomplete,
        backend: BackendKind.npu,
        supportImage: false,
        supportAudio: false,
        host: asked,
      ),
      isNull,
    );
    expect(asked.asked, isEmpty);

    final none = _Host('android_arm64');
    expect(
      await liteRtLmOnDeviceNpuCompile(
        path: '${root.path}/m.litertlm',
        bundle: generic,
        backend: BackendKind.npu,
        supportImage: false,
        supportAudio: false,
        host: none,
      ),
      isNull,
    );
    expect(none.asked, isEmpty);

    // Its vision encoder is compiled for another vendor, which decides.
    final stamped = await bundle(visionStamp: ('IntelOpenVINO', 'PTL'));
    final vision = _Host('windows_x64');
    expect(
      await liteRtLmOnDeviceNpuCompile(
        path: '${root.path}/m.litertlm',
        bundle: stamped,
        backend: BackendKind.npu,
        supportImage: true,
        supportAudio: false,
        host: vision,
      ),
      isNull,
    );
    expect(vision.asked, isEmpty);
  });
}
