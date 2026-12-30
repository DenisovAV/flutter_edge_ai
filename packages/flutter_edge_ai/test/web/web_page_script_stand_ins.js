// Stand-ins for the page scripts an app loads and the test page does not:
// the calls core makes on web/cache_api.js and web/opfs_helper.js, over the
// page's real Cache API and OPFS. test/core/web_page_script_stand_ins_test.dart
// holds each one to a function of the same name and arity in the real file.
// Loaded by test/web/web_uninstall_storage_test.dart.

// --- web/cache_api.js ---
window.cacheHas = async function(cacheName, url) {
  return !!(await (await caches.open(cacheName)).match(url));
};
window.cacheDelete = async function(cacheName, url) {
  return (await caches.open(cacheName)).delete(url);
};
window.cacheDeleteCache = async function(cacheName) {
  return caches.delete(cacheName);
};
window.cacheGetAllKeys = async function(cacheName) {
  return (await (await caches.open(cacheName)).keys()).map((r) => r.url);
};
window.blobUrlRevoke = function(blobUrl) {
  URL.revokeObjectURL(blobUrl);
};

// --- web/opfs_helper.js ---
window.flutterGemmaOPFS = {
  async isModelCached(filename) {
    const dir = await navigator.storage.getDirectory();
    try { await dir.getFileHandle(filename); return true; } catch (_) { return false; }
  },
  async getCachedModelSize(filename) {
    const dir = await navigator.storage.getDirectory();
    try { return (await (await dir.getFileHandle(filename)).getFile()).size; } catch (_) { return null; }
  },
  // As the real one orders it: the file is created before the body arrives,
  // a failed body is aborted and leaves the file there (removed on an abort
  // only).
  async downloadToOPFS(url, filename, authToken, onProgress, abortSignal) {
    const response = await fetch(url);
    if (!response.ok) throw new Error(`HTTP ${response.status}: ${response.statusText}`);
    const dir = await navigator.storage.getDirectory();
    const w = await (await dir.getFileHandle(filename, {create: true})).createWritable();
    try {
      const reader = response.body.getReader();
      while (true) {
        const {done, value} = await reader.read();
        if (done) break;
        await w.write(value);
      }
      await w.close();
    } catch (error) {
      try { await w.abort(); } catch (_) { /* ignore */ }
      if (error.name === 'AbortError') {
        try { await dir.removeEntry(filename); } catch (_) { /* ignore */ }
      }
      throw error;
    }
    onProgress(100);
    return true;
  },
};
