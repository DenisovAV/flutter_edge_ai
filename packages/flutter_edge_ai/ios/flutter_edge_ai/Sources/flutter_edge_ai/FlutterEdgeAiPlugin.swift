import Flutter

public class FlutterEdgeAiPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
      // Bundled resources method channel
      let bundledChannel = FlutterMethodChannel(
        name: "flutter_gemma_bundled",
        binaryMessenger: registrar.messenger())
      bundledChannel.setMethodCallHandler { (call, result) in
        if call.method == "getBundledResourcePath" {
          guard let args = call.arguments as? [String: Any],
                let resourceName = args["resourceName"] as? String else {
            result(FlutterError(code: "INVALID_ARGS",
                               message: "resourceName is required",
                               details: nil))
            return
          }

          // Look the resource up by its full name. Splitting it at the dots
          // kept only the first two parts, so "g2p_dict.txt.gz" was searched
          // as "g2p_dict" + "txt" and never found.
          if let path = Bundle.main.path(forResource: resourceName, ofType: nil) {
            result(path)
          } else {
            result(FlutterError(code: "NOT_FOUND",
                               message: "Resource not found in bundle: \(resourceName)",
                               details: nil))
          }
        } else if call.method == "setExcludedFromBackup" {
          // Install storage v2 (core 2.9.0): the v2 root is excluded from
          // iCloud and Finder backups. A failure is reported to Dart.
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
        } else {
          result(FlutterMethodNotImplemented)
        }
      }
  }
}
