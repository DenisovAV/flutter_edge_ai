// Adapted from llamadart Studio's AndroidNpuHost.prepareHexagonAssets
// (https://github.com/leehack/llamadart, apps/studio).
//
// MIT License
//
// Copyright (c) 2024 Jhin Lee
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

package dev.llamadart.flutter_edge_ai_llama_demo

import android.util.Log
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import org.json.JSONObject

/**
 * Extracts the Hexagon DSP skeletons that the `stageHexagonAssets<Variant>`
 * Gradle task packaged under `assets/hexagon/` into an app-private directory
 * llamadart can hand to the DSP loader.
 *
 * The directory is `noBackupFilesDir/llamadart_hexagon/<sha256 of
 * hexagon-assets.json>/` (outside Auto Backup), holding the skeletons under
 * their own names (`libggml-htp-vNN.so`), the manifest and the notices. It is
 * written to a temporary directory and renamed into place, so a directory with
 * that name is always complete; a later build with other skeletons gets
 * another name, and the older directories are deleted.
 */
object HexagonAssets {
    const val ASSET_DIR = "hexagon"
    private const val MANIFEST = "hexagon-assets.json"
    private const val NOTICES = "HEXAGON-NOTICES.txt"
    private const val ROOT = "llamadart_hexagon"
    private const val TAG = "HexagonAssets"

    /** Skeletons are packaged as `.so.bin`, so no tool takes them for host libraries. */
    private val stagedSkeleton = Regex("libggml-htp-v[0-9]+\\.so\\.bin")

    /**
     * Returns the canonical path of the extracted directory, or throws.
     * Serialized: two engines of one process must not sweep each other's
     * staging directory. (An app running several processes would also need a
     * file lock; this one runs one.)
     */
    @Synchronized
    fun prepare(
        noBackupFilesDir: File,
        names: List<String>,
        openAsset: (String) -> InputStream,
    ): String {
        val skeletons = names.filter(stagedSkeleton::matches)
        if (MANIFEST !in names || NOTICES !in names || skeletons.isEmpty()) {
            throw IOException("Hexagon DSP assets are not packaged in this build.")
        }
        // Installed name -> packaged asset name.
        val files = skeletons.associateBy { it.removeSuffix(".bin") } +
            mapOf(NOTICES to NOTICES, MANIFEST to MANIFEST)
        val manifest = openAsset(MANIFEST).use { it.readBytes() }
        val digests = JSONObject(String(manifest, Charsets.UTF_8)).getJSONObject("files")
        val root = File(noBackupFilesDir, ROOT).canonicalFile
        if (!root.isDirectory && !root.mkdirs()) throw IOException("Cannot create $root.")
        val key = sha256(manifest)
        val target = File(root, key)

        if (!isComplete(target, files.keys, manifest, digests)) {
            val staging = Files.createTempDirectory(root.toPath(), "$key.tmp").toFile()
            try {
                for ((installed, asset) in files) {
                    val bytes = openAsset(asset).use { it.readBytes() }
                    if (installed != MANIFEST) {
                        val entry = if (installed == NOTICES) NOTICES else "assets/hexagon/$installed"
                        val expected = digests.optString(entry)
                        if (expected.isEmpty() || sha256(bytes) != expected) {
                            throw IOException("SHA-256 of $installed disagrees with $MANIFEST.")
                        }
                    }
                    File(staging, installed).writeBytes(bytes)
                }
                if (target.exists()) target.deleteRecursively()
                try {
                    Files.move(staging.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE)
                } catch (e: IOException) {
                    // Another extraction won the rename: use its directory.
                    if (!isComplete(target, files.keys, manifest, digests)) throw e
                }
            } finally {
                if (staging.exists()) staging.deleteRecursively()
            }
        }
        // Older builds' directories and interrupted extractions.
        // A failed delete only costs space; it is logged, never thrown.
        root.listFiles()?.forEach {
            if (it.name != key && !it.deleteRecursively()) {
                Log.w(TAG, "Could not delete the stale skeleton directory ${it.path}")
            }
        }
        return target.canonicalPath
    }

    /**
     * Whether [dir] holds exactly [names] with the manifest's contents. The
     * files are hashed (about 10 MB, once per process): a crash after the
     * rename can leave truncated files, which llamadart would refuse forever.
     */
    private fun isComplete(
        dir: File,
        names: Set<String>,
        manifest: ByteArray,
        digests: JSONObject,
    ): Boolean {
        if (!dir.isDirectory) return false
        val present = dir.listFiles() ?: return false
        if (present.map { it.name }.toSet() != names || !present.all { it.isFile }) return false
        if (!File(dir, MANIFEST).readBytes().contentEquals(manifest)) return false
        return present.filter { it.name != MANIFEST }.all { file ->
            val entry = if (file.name == NOTICES) NOTICES else "assets/hexagon/${file.name}"
            sha256(file.readBytes()) == digests.optString(entry)
        }
    }

    private fun sha256(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
}
