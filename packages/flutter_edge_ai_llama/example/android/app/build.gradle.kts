import groovy.json.JsonSlurper
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "dev.llamadart.flutter_edge_ai_llama_demo"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // Example application identity.
        applicationId = "dev.llamadart.flutter_edge_ai_llama_demo"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 28
        // Flutter owns ABI selection for split APKs; only constrain fat APKs/AABs.
        if (project.findProperty("split-per-abi") != "true") {
            ndk {
                abiFilters.clear()
                abiFilters += listOf("arm64-v8a", "x86_64")
            }
        }
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    packaging {
        // llamadart's Hexagon host module is verified against hexagon-assets.json
        // at load, so it must reach the device as built: unstripped, and
        // extracted to nativeLibraryDir (where llamadart looks for it).
        jniLibs.useLegacyPackaging = true
        jniLibs.keepDebugSymbols += setOf("**/libllamadart.so", "**/libggml-hexagon.so")
    }

    buildTypes {
        release {
            // Example builds use development signing; distributors supply their own key.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

// Hexagon NPU (experimental): llamadart's build hook packages only the host
// module (libggml-hexagon.so) as a code asset. The DSP skeletons are ELF32
// Hexagon files, not host libraries, so the app packages them itself: this
// task copies them from the hook's verified sidecar into the APK's assets as
// `hexagon/*.so.bin`, and MainActivity extracts them at run time.
// Adapted from llamadart Studio's StageHexagonAssets (MIT, Copyright (c) 2024
// Jhin Lee; see HexagonAssets.kt for the notice).
abstract class StageHexagonAssets : DefaultTask() {
    /** Flutter's arm64 native-assets directory for this variant (absent without arm64). */
    @get:Internal
    abstract val packagedLibDir: DirectoryProperty

    /**
     * llamadart's `.dart_tool/llamadart/native_bundles_v2`: every release tag,
     * in the hook's three layouts (`<tag>/`, `local/<sha1>/<tag>/` for a local
     * native override, `github/<owner>/<repo>/<tag>/` for another repository).
     */
    @get:Internal
    abstract val nativeBundles: DirectoryProperty

    // Declared inputs, so a new llamadart (new libraries, a new sidecar) reruns
    // the task and its checks instead of leaving older skeletons in place.
    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    val packagedLibraries: FileTree
        get() = packagedLibDir.get().asFileTree.matching { include(LIBRARY, HOST) }

    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    val sidecars: FileTree
        get() = nativeBundles.get().asFileTree.matching { include("**/$SIDECAR/**") }

    /**
     * Whether android-arm64 is among the platforms Flutter builds for this
     * invocation ([flutterTargetsArm64]).
     */
    @get:Input
    abstract val targetsArm64: Property<Boolean>

    @get:OutputDirectory
    abstract val assets: DirectoryProperty

    @TaskAction
    fun stage() {
        val output = assets.get().asFile
        output.deleteRecursively()
        output.mkdirs()
        val libraries = packagedLibDir.get().asFile
        val library = File(libraries, LIBRARY)
        val host = File(libraries, HOST)
        if (!targetsArm64.get()) {
            logger.lifecycle("android-arm64 is not a target of this build: no Hexagon assets staged.")
            return
        }
        // llamadart packs libllamadart.so for every Android target, so an
        // arm64 build without it means Flutter writes native assets elsewhere.
        if (!library.isFile) {
            throw GradleException(
                "android-arm64 is a target, but there is no $LIBRARY under $libraries: " +
                    "update the path of stageHexagonAssets to this Flutter's layout."
            )
        }
        // The hook packs the Hexagon host module only when hexagon is selected.
        if (!host.isFile) {
            logger.lifecycle("No $HOST in the arm64 build (hexagon not selected): no Hexagon assets staged.")
            return
        }
        checkPageAlignment(host)
        val libraryDigest = sha256(library.readBytes())
        val hostDigest = sha256(host.readBytes())
        val sidecar = nativeBundles.get().asFile
            .walkTopDown().maxDepth(7)
            .filter { it.isDirectory && it.name == "extracted" && it.parentFile.name == SIDECAR_BUNDLE }
            .filter { File(it, MANIFEST).isFile }
            .firstOrNull { dir ->
                val files = manifestFiles(File(dir, MANIFEST))
                files[LIBRARY] == libraryDigest && files[HOST] == hostDigest
            } ?: throw GradleException(
                "No llamadart Hexagon sidecar under ${nativeBundles.get().asFile} matches " +
                    "the packaged $LIBRARY ($libraryDigest) and $HOST ($hostDigest)."
            )
        val files = manifestFiles(File(sidecar, MANIFEST))
        val staged = files.filterKeys { it == NOTICES || SKELETON.matches(it) }
        if (NOTICES !in staged || staged.size < 2) {
            throw GradleException("$sidecar/$MANIFEST lists no notices or no DSP skeletons.")
        }
        val hexagon = File(output, "hexagon").apply { mkdirs() }
        // The two libraries were checked as packaged; the rest is in the sidecar.
        for ((name, digest) in files - LIBRARY - HOST) {
            val file = File(sidecar, name)
            if (!file.isFile || sha256(file.readBytes()) != digest) {
                throw GradleException("SHA-256 of $file disagrees with $MANIFEST.")
            }
            if (name in staged) {
                val base = file.name
                file.copyTo(File(hexagon, if (base == NOTICES) base else "$base.bin"))
            }
        }
        File(sidecar, MANIFEST).copyTo(File(hexagon, MANIFEST))
        logger.lifecycle("Staged ${staged.size} Hexagon assets from $sidecar.")
    }

    /**
     * Fails unless every PT_LOAD segment of the ELF64 [file] is aligned to at
     * least 16 KB, which Google Play requires of an arm64 library.
     */
    private fun checkPageAlignment(file: File) {
        val elf = ByteBuffer.wrap(file.readBytes())
            .order(ByteOrder.LITTLE_ENDIAN)
        if (elf.getInt(0) != 0x464c457f || elf.get(4).toInt() != 2 || elf.get(5).toInt() != 1) {
            throw GradleException("$file is not a little-endian ELF64 library.")
        }
        val phoff = elf.getLong(0x20).toInt()
        val phentsize = elf.getShort(0x36).toInt()
        val phnum = elf.getShort(0x38).toInt()
        var loads = 0
        for (i in 0 until phnum) {
            val header = phoff + i * phentsize
            if (elf.getInt(header) != 1) continue // PT_LOAD
            loads++
            val align = elf.getLong(header + 0x30)
            if (align < 16384) {
                throw GradleException("$file has a PT_LOAD segment aligned to $align, not 16 KB.")
            }
        }
        if (loads == 0) throw GradleException("$file has no PT_LOAD segment.")
    }

    private fun manifestFiles(manifest: File): Map<String, String> {
        val document = JsonSlurper().parse(manifest) as? Map<*, *>
        val files = document?.get("files") as? Map<*, *>
            ?: throw GradleException("$manifest has no file digests.")
        return files.entries.associate { (k, v) -> k as String to v as String }
    }

    private fun sha256(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    private companion object {
        const val MANIFEST = "hexagon-assets.json"
        const val NOTICES = "HEXAGON-NOTICES.txt"
        const val LIBRARY = "libllamadart.so"
        const val HOST = "libggml-hexagon.so"
        const val SIDECAR_BUNDLE = "android-arm64-hexagon"
        const val SIDECAR = "$SIDECAR_BUNDLE/extracted"
        val SKELETON = Regex("assets/hexagon/libggml-htp-v[0-9]+\\.so")
    }
}

/**
 * Whether Flutter builds android-arm64 in this invocation: the platforms of
 * the `target-platform` property (`flutter build apk --target-platform`,
 * `flutter run` on a device), else Flutter 3.50's defaults, which include it
 * (`FlutterPluginUtils.getTargetPlatforms`, `DEFAULT_PLATFORMS`).
 */
fun flutterTargetsArm64(): Boolean {
    val requested = project.findProperty("target-platform") as String?
        ?: return true
    return "android-arm64" in requested.split(",").map { it.trim() }
}

/**
 * llamadart's package root, from the nearest `.dart_tool/package_config.json`
 * above the Android project (the app's own, or a pub workspace root's). Read
 * when a staging task runs, so configuration works before `pub get`.
 */
fun llamadartRoot(): File {
    val config = generateSequence(rootProject.projectDir.parentFile) { it.parentFile }
        .map { File(it, ".dart_tool/package_config.json") }
        .firstOrNull { it.isFile }
        ?: throw GradleException("No .dart_tool/package_config.json: run flutter pub get.")
    val packages = (JsonSlurper().parse(config) as Map<*, *>)["packages"] as List<*>
    val entry = packages.map { it as Map<*, *> }.singleOrNull { it["name"] == "llamadart" }
        ?: throw GradleException("$config does not resolve llamadart.")
    return File(config.parentFile.toURI().resolve(entry["rootUri"] as String))
}

androidComponents {
    onVariants { variant ->
        val name = variant.name.replaceFirstChar { it.uppercase() }
        val stage = tasks.register<StageHexagonAssets>("stageHexagonAssets$name") {
            // Fails the build when Flutter's task is gone (renamed in a later
            // Flutter), instead of staging from libraries that were never built.
            dependsOn(providers.provider {
                tasks.findByName("compileFlutterBuild$name")
                    ?: throw GradleException(
                        "No compileFlutterBuild$name task: this Flutter's Gradle plugin " +
                            "names its build tasks differently; update stageHexagonAssets."
                    )
            })
            // Where Flutter 3.50's compileFlutterBuild<Variant> writes native
            // assets (CopyFlutterJniLibsTask reads the same directory).
            packagedLibDir.set(
                layout.buildDirectory.dir(
                    "intermediates/flutter/${variant.name}/native_assets/jniLibs/lib/arm64-v8a"
                )
            )
            targetsArm64.set(providers.provider { flutterTargetsArm64() })
            nativeBundles.set(
                layout.dir(providers.provider {
                    File(llamadartRoot(), ".dart_tool/llamadart/native_bundles_v2")
                })
            )
        }
        variant.sources.assets?.addGeneratedSourceDirectory(stage, StageHexagonAssets::assets)
    }
}
