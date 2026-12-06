import FlutterMacOS

// Inference runs in Dart (FlutterEdgeAiDesktop) over dart:ffi, with native
// libraries bundled by hook/build.dart (Native Assets).
public class FlutterEdgeAiPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    // Inference is pure Dart over dart:ffi; the channel serves install
    // storage v2 only.
    let bundledChannel = FlutterMethodChannel(
      name: "flutter_gemma_bundled",
      binaryMessenger: registrar.messenger)
    bundledChannel.setMethodCallHandler { (call, result) in
      if call.method == "setExcludedFromBackup" {
        setExcludedFromBackup(call, result)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

/// Install storage v2: flags a directory as excluded from backup (iCloud,
/// Finder and Time Machine). File operations can reset the flag, so core
/// flags each installation's directory again once written.
func setExcludedFromBackup(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
  guard let args = call.arguments as? [String: Any],
        let path = args["path"] as? String else {
    result(FlutterError(code: "INVALID_ARGS", message: "path is required", details: nil))
    return
  }
  var url = URL(fileURLWithPath: path, isDirectory: true)
  var values = URLResourceValues()
  values.isExcludedFromBackup = true
  do {
    try url.setResourceValues(values)
    result(nil)
  } catch {
    result(FlutterError(code: "BACKUP_FLAG_FAILED",
                        message: error.localizedDescription,
                        details: nil))
  }
}
