// Opt-in NVIDIA TensorRT-RTX stack for hook/build.dart
// (`nvidia_tensorrt_rtx: true`), Linux x64 and Windows x64.
//
// NVIDIA's TensorRT for RTX runtime and its CUDA runtime are NVIDIA's code:
// the TensorRT-RTX SLA lets an application carry them "as incorporated into
// a software application", the CUDA EULA's Attachment A lists the CUDA
// runtime as redistributable with an application (unmodified on Linux: no
// patchelf). So, like Qualcomm's QNN runtime, they would reach users only
// inside the app that opted in, fetched at build time from NVIDIA's own
// publication on PyPI (immutable, anonymous URLs; the source Google's
// `ai-edge-litert-sdk-nvidia` sdist depends on). Only the libraries would be
// extracted from the wheels, each checked against the sha256 below.
//
// THIS PRE-RELEASE FETCHES NOTHING. Which licence text governs (the
// TensorRT-RTX SLA, or the wheel's TensorRT SLA, whose supplement names only
// libnvinfer) is under review, so the hook refuses the define with
// [nvidiaTensorRtRtxRefusal] before any download. The pins are kept here so
// that the decision is the only thing left to change.
//
// LiteRT's NVIDIA dispatch and compiler plugin are not NVIDIA's code
// (Apache-2.0) and are not in this table: where they come from is not decided
// (`npuDispatchInNativeTarball`, [nvidiaLiteRtLibsSource]).
//
// Everything here is data and pure functions, so it is unit-tested without a
// build.
import 'package:litertlm_dart/src/runtime/npu_stacks.dart';

/// The TensorRT for RTX release the LiteRT pin builds its NVIDIA dispatch
/// against (`third_party/nvidia_sdk/repositories.bzl` at LiteRT a5d835ce).
const nvidiaTensorRtRtxVersion = '1.7.1.116';

/// The CUDA runtime release of the same pin (CUDA 12.9: cudart 12.9.79).
const nvidiaCudaRuntimeVersion = '12.9.79';

/// One library the hook would take out of an NVIDIA wheel: the wheel's URL
/// and sha256 (PyPI's, checked on download 2026-12-07), the member's path in
/// the wheel, and the extracted file's sha256 and name in the build.
typedef NvidiaRuntimeFile = ({
  String abi,
  String lib,
  String wheel,
  String wheelUrl,
  String wheelSha256,
  String member,
  String fileName,
  String fileSha256,
});

const _pypi = 'https://files.pythonhosted.org/packages';

/// The pinned NVIDIA runtime files, per target ABI (`Abi.current()`
/// spelling). From the measurements in the backend audit
/// (trtrtx-report.md section 1.3).
const List<NvidiaRuntimeFile> nvidiaRuntimeFiles = [
  (
    abi: 'linux_x64',
    lib: nvidiaTensorRtLib,
    wheel:
        'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-manylinux_2_28_x86_64.whl',
    wheelUrl:
        '$_pypi/1b/a3/6837578774740a487e1943066037ebffaf535cc04998004058648d1cbc72/'
        'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-manylinux_2_28_x86_64.whl',
    wheelSha256:
        '68c2615fef1556e7721235682f460f3d78ab89df320a3f34a416367b144817a8',
    member: 'tensorrt_rtx_libs/libtensorrt_rtx.so.1',
    fileName: 'libtensorrt_rtx.so.1',
    fileSha256:
        'fa73b07d275bd89caee07110122c44702d7ab54a8c915c005e7732a66a6b776e',
  ),
  (
    abi: 'linux_x64',
    lib: nvidiaCudaRuntimeLib,
    wheel:
        'nvidia_cuda_runtime_cu12-12.9.79-py3-none-manylinux2014_x86_64.'
        'manylinux_2_17_x86_64.whl',
    wheelUrl:
        '$_pypi/bc/46/a92db19b8309581092a3add7e6fceb4c301a3fd233969856a8cbf042cd3c/'
        'nvidia_cuda_runtime_cu12-12.9.79-py3-none-manylinux2014_x86_64.'
        'manylinux_2_17_x86_64.whl',
    wheelSha256:
        '25bba2dfb01d48a9b59ca474a1ac43c6ebf7011f1b0b8cc44f54eb6ac48a96c3',
    member: 'nvidia/cuda_runtime/lib/libcudart.so.12',
    fileName: 'libcudart.so.12',
    fileSha256:
        '256e6409e4f06f618e1fb53d4844a6b81cdded1013afa8ade40c22f99eb133b7',
  ),
  (
    abi: 'windows_x64',
    lib: nvidiaTensorRtLib,
    wheel: 'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-win_amd64.whl',
    wheelUrl:
        '$_pypi/84/29/9b841a9a244444b39ea93e6f7575c4f90a0035b8eb486ff92a0eca653efc/'
        'tensorrt_rtx_cu12_libs-1.7.1.116-py3-none-win_amd64.whl',
    wheelSha256:
        '28defeb3aca647646308d00f9fe32e91da37920fb1b121f1c5adbd774cd52358',
    member: 'tensorrt_rtx_libs/tensorrt_rtx_1_7.dll',
    fileName: 'tensorrt_rtx_1_7.dll',
    fileSha256:
        '76fa47b594074bc5626244be1f4b6157f7d93474adb2192c7d4b91bd30b6e135',
  ),
  (
    abi: 'windows_x64',
    lib: nvidiaCudaRuntimeLib,
    wheel: 'nvidia_cuda_runtime_cu12-12.9.79-py3-none-win_amd64.whl',
    wheelUrl:
        '$_pypi/59/df/e7c3a360be4f7b93cee39271b792669baeb3846c58a4df6dfcf187a7ffab/'
        'nvidia_cuda_runtime_cu12-12.9.79-py3-none-win_amd64.whl',
    wheelSha256:
        '8e018af8fa02363876860388bd10ccb89eb9ab8fb0aa749aaf58430a9f7c4891',
    member: 'nvidia/cuda_runtime/bin/cudart64_12.dll',
    fileName: 'cudart64_12.dll',
    fileSha256:
        '760c38928bbe5759f7b31ed6692599eb7ec83cedd5702e84c2b72028a89837e1',
  ),
];

/// Where LiteRT's own NVIDIA libraries ([nvidiaDispatchLib],
/// [nvidiaCompilerPluginLib]) come from. TODO: not decided — our CI build
/// from the LiteRT pin (shipped in the Linux x64 and Windows x64 archives) or
/// Google's nightly `litert_prebuilts_<date>.zip` (sha256-pinned per member by
/// `ai-edge-litert-sdk-nvidia`). Null until then.
const String? nvidiaLiteRtLibsSource = null;

/// The build-time refusal of [nvidiaTensorRtRtxUserDefine] in this
/// pre-release, said before anything is fetched.
const nvidiaTensorRtRtxRefusal =
    '[litertlm_dart] $nvidiaTensorRtRtxUserDefine: NVIDIA\'s licence terms '
    'are under review; fetching the TensorRT-RTX runtime is not enabled in '
    'this pre-release. Remove $nvidiaTensorRtRtxUserDefine from '
    'hooks.user_defines.litertlm_dart to build.';

/// What the hook does for an app that set [nvidiaTensorRtRtxUserDefine] and
/// builds for [targetAbi]: throws a [StateError] with
/// [nvidiaTensorRtRtxRefusal] on the ABIs the stack is for. The hook calls it
/// for those ABIs only.
Never refuseNvidiaTensorRtRtx(String targetAbi) =>
    throw StateError('$nvidiaTensorRtRtxRefusal (target $targetAbi)');
