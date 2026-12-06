# Android manifest entries for litertlm_dart

The GPU and the NPU load vendor libraries that Android hands out only when the app's `android/app/src/main/AndroidManifest.xml` declares them. Put the entries inside `<application>`. Each is `android:required="false"`: a device without the library still installs the app. Declare the groups for the backends you use. The MediaTek names are what Google's `litert-npu-runtime-mediatek` AAR declares, plus `libneuronusdk_adapter.10.mtk.so`, which the dispatch asks for on NeuroPilot 10 devices; the generic `libneuron_adapter.so` is left out on purpose, because the dispatch keeps the last adapter that opens and could replace the device's own with it.

```xml
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <application>
        <!-- GPU (OpenCL) -->
        <uses-native-library android:name="libvndksupport.so" android:required="false"/>
        <uses-native-library android:name="libOpenCL.so" android:required="false"/>
        <uses-native-library android:name="libOpenCL-car.so" android:required="false"/>
        <uses-native-library android:name="libOpenCL-pixel.so" android:required="false"/>

        <!-- Qualcomm NPU (qualcomm_npu: true) -->
        <uses-native-library android:name="libcdsprpc.so" android:required="false"/>

        <!-- Google Tensor NPU (google_tensor_npu: true) -->
        <uses-native-library android:name="libedgetpu_litert.so" android:required="false"/>
        <uses-native-library android:name="libedgetpu_util.so" android:required="false"/>

        <!-- MediaTek NPU (mediatek_npu: true): NeuroPilot -->
        <uses-native-library android:name="libneuron_adapter_mgvi.so" android:required="false"/>
        <uses-native-library android:name="libneuronusdk_adapter.10.mtk.so" android:required="false"/>
        <uses-native-library android:name="libneuronusdk_adapter.9.mtk.so" android:required="false"/>
        <uses-native-library android:name="libneuronusdk_adapter.mtk.so" android:required="false"/>
        <uses-native-library android:name="libneuron_sys_util.mtk.so" android:required="false"/>
        <uses-native-library android:name="libapuwareutils_v2.mtk.so" android:required="false"/>
        <uses-native-library android:name="libapuwareutils.mtk.so" android:required="false"/>
        <uses-native-library android:name="libapuwareapusys_v2.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpuop_mtk_nn.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpuop_mtk_cv.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpu_runtime_pub.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpu_engine_pub.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpu_pattern_pub.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpuop25_mtk_nn.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpuop25_mtk_cv.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpu_runtime_25_pub.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpu_engine_25_pub.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpu_pattern_25_pub.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpu_config.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpup30_mtk_nn.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpup30_mtk_cv.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpu_runtime_30.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpu_engine_30.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpu_pattern_30.mtk.so" android:required="false"/>
        <uses-native-library android:name="libmvpuop30_mtk_nn.mtk.so" android:required="false"/>

        <!-- ... the rest of your application ... -->
    </application>
</manifest>
