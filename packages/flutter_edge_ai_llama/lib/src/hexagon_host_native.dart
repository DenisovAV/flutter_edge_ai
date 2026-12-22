import 'dart:ffi';

/// Whether this host can run llama.cpp's Qualcomm Hexagon NPU path: Android
/// arm64 only. llamadart also accepts `ComputeDevice.npu` on Linux x64, where
/// it means OpenVINO, which this connector does not offer.
bool isHexagonHost() => Abi.current() == Abi.androidArm64;
