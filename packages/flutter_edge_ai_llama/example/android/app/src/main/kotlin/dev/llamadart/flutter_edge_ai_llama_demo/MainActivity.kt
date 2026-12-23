package dev.llamadart.flutter_edge_ai_llama_demo

import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private var hexagonExecutor: ExecutorService? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val executor = Executors.newSingleThreadExecutor()
        hexagonExecutor = executor
        val main = Handler(Looper.getMainLooper())
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "prepareHexagonAssets") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                // Hashing and copying a few MB of skeletons stays off the
                // platform thread; the reply goes back on it.
                executor.execute {
                    try {
                        val dir = HexagonAssets.prepare(
                            noBackupFilesDir,
                            assets.list(HexagonAssets.ASSET_DIR).orEmpty().toList(),
                        ) { name -> assets.open("${HexagonAssets.ASSET_DIR}/$name") }
                        main.post { result.success(dir) }
                    } catch (e: Throwable) {
                        // Throwable: an OutOfMemoryError or a linkage error
                        // must reach Dart too, or the call never completes.
                        main.post {
                            result.error(
                                "hexagon_assets_unavailable",
                                e.toString(),
                                Log.getStackTraceString(e),
                            )
                        }
                    }
                }
            }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler(null)
        hexagonExecutor?.shutdown()
        hexagonExecutor = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private companion object {
        const val CHANNEL = "flutter_edge_ai_llama_demo/hexagon"
    }
}
