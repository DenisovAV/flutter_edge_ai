import FlutterMacOS
import Foundation

// Inference is in Dart (FlutterEdgeAiDesktop) over dart:ffi; native libs are
// bundled via hook/build.dart (Native Assets). The one native method here is
// the install storage v2 root's backup exclusion (core 2.9.0).
public class FlutterEdgeAiPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let bundledChannel = FlutterMethodChannel(
      name: "flutter_gemma_bundled",
      binaryMessenger: registrar.messenger)
    bundledChannel.setMethodCallHandler { (call, result) in
      guard call.method == "setExcludedFromBackup" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let args = call.arguments as? [String: Any],
            let path = args["path"] as? String else {
        result(FlutterError(code: "INVALID_ARGS",
                           message: "path is required",
                           details: nil))
        return
      }
      var url = URL(fileURLWithPath: path, isDirectory: true)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      do {
        try url.setResourceValues(values)
        result(nil)
      } catch {
        let nsError = error as NSError
        result(FlutterError(code: "BACKUP_EXCLUSION_FAILED",
                           message: error.localizedDescription,
                           details: ["path": path,
                                     "domain": nsError.domain,
                                     "code": nsError.code]))
      }
    }
  }
}
