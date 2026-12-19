#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#include <unistd.h>
#include <fcntl.h>
#include <dlfcn.h>
#endif

#ifdef _WIN32
#define STREAM_PROXY_EXPORT __declspec(dllexport)
#else
#define STREAM_PROXY_EXPORT __attribute__((visibility("default")))
#endif

// The callback shapes our Dart NativeCallable expects. LiteRT-LM hands its
// callback an opaque chunk read through accessors; adapting that to these
// shapes is this file's job.
typedef void (*LiteRtLmStreamCallback)(void* callback_data, const char* chunk,
                                       _Bool is_final, const char* error_msg);
typedef void (*LiteRtLmStreamCallbackV2)(void* callback_data, const char* chunk,
                                         _Bool is_final, const char* error_msg,
                                         const char* finish_reason,
                                         const char* executor_stats_json);

// LiteRT-LM C API 1.x (v0.19.0 on): the stream callback LiteRT-LM calls, and
// the chunk accessors. Each accessor returns a LiteRtLmStatusCode (0 = OK) and
// writes its value through an out-parameter. The finish_reason and
// executor_stats_json accessors were added in C API 1.2.0 (v0.21.0) and are
// optional in stream_proxy_create_v2.
typedef void (*LiteRtLmChunkCallback)(void* callback_data, const void* chunk);
typedef int (*ChunkGetTextFn)(const void* chunk, const char** out_text);
typedef int (*ChunkGetErrorFn)(const void* chunk, const char** out_error);
typedef int (*ChunkIsFinalFn)(const void* chunk, _Bool* out_is_final);
typedef int (*ChunkGetFinishReasonFn)(const void* chunk,
                                       const char** out_finish_reason);
typedef int (*ChunkGetExecutorStatsJsonFn)(
    const void* chunk, const char** out_executor_stats_json);

// ── stream_proxy_create_v1 / stream_proxy_create_v2 ──────────────────────
// One proxy per stream. The caller (Dart) resolves the accessors with
// `lookup` on the libLiteRtLm it drives and passes them in, so the shim keeps
// nothing process-global and cannot hold another library's symbols. The Dart
// client refuses a library whose C API is not 1.x before it gets here, so
// there is no other accessor shape to choose from.
//
// Dart treats a chunk with an error, and a final chunk, as the end of the
// turn: it ends the turn (which releases the engine for the next one) and
// closes the callback. So the proxy hands Dart exactly one terminal chunk,
// and only on the chunk LiteRT-LM marks final, when native has stopped:
// - an accessor that fails, or a copy that runs out of memory, is recorded,
//   later text is dropped, and the recorded error is delivered with the final
//   chunk;
// - an error LiteRT-LM reports on a chunk that is not final is held the same
//   way.
// Nothing on a failure path allocates: the error message buffer is allocated
// when the proxy is created. When is_final itself cannot be read, the end of
// the stream cannot be seen: the chunk is dropped, and if that was the final
// chunk the proxy (a few words) is never freed and Dart never gets its end;
// freeing it then would hand LiteRT-LM's next callback freed memory.
//
// v2 reads finish_reason and executor_stats_json on the final chunk only when
// no error occurred; passing NULL for either optional accessor delivers NULL
// for that field. Empty strings are treated as absent (NULL).
//
// A send that LiteRT-LM refuses (send_message_stream returns non-OK) never
// calls back; the caller frees that proxy with stream_proxy_destroy_v1 or
// stream_proxy_destroy_v2.

#ifdef STREAM_PROXY_TEST_HOOKS
// The host test counts and fails allocations (stream_proxy_test.c).
void* stream_proxy_test_malloc(size_t size);
void stream_proxy_test_free(void* ptr);
#define PROXY_MALLOC stream_proxy_test_malloc
#define PROXY_FREE stream_proxy_test_free
#else
#define PROXY_MALLOC malloc
#define PROXY_FREE free
#endif

enum { kProxyMessageSize = 192 };

typedef struct {
  int is_v2;
  LiteRtLmStreamCallback dart_callback;
  LiteRtLmStreamCallbackV2 dart_callback_v2;
  void* dart_data;
  ChunkGetTextFn get_text;
  ChunkGetErrorFn get_error;
  ChunkIsFinalFn is_final;
  ChunkGetFinishReasonFn get_finish_reason;
  ChunkGetExecutorStatsJsonFn get_executor_stats_json;
  // The first failure, delivered with the final chunk: `message` (the
  // preallocated buffer) or a copy of LiteRT-LM's own error. NULL while the
  // stream is fine.
  char* pending_error;
  // Preallocated, kProxyMessageSize bytes; handed to Dart as the error, or
  // freed with the proxy.
  char* message;
} ProxyData;

static char* proxy_dup(const char* s) {
  size_t n = strlen(s) + 1;
  char* copy = (char*)PROXY_MALLOC(n);
  if (copy != NULL) memcpy(copy, s, n);
  return copy;
}

static void proxy_free(ProxyData* proxy) {
  if (proxy->pending_error != NULL && proxy->pending_error != proxy->message) {
    PROXY_FREE(proxy->pending_error);
  }
  PROXY_FREE(proxy->message);
  PROXY_FREE(proxy);
}

// Records the first failure; `status` 0 means an allocation failure.
static void proxy_note_failure(ProxyData* proxy, const char* what, int status) {
  if (proxy->pending_error != NULL) return;
  if (status != 0) {
    snprintf(proxy->message, kProxyMessageSize,
             "stream_proxy: %s failed with LiteRtLmStatusCode %d", what,
             status);
  } else {
    snprintf(proxy->message, kProxyMessageSize, "stream_proxy: %s", what);
  }
  proxy->pending_error = proxy->message;
}

// The final chunk of a stream that failed: the recorded error, ownership to
// Dart, then the proxy is freed.
static void proxy_end_failed(ProxyData* proxy) {
  char* error = proxy->pending_error;
  if (error == proxy->message) proxy->message = NULL;
  proxy->pending_error = NULL;
  if (proxy->is_v2) {
    proxy->dart_callback_v2(proxy->dart_data, NULL, 1, error, NULL, NULL);
  } else {
    proxy->dart_callback(proxy->dart_data, NULL, 1, error);
  }
  proxy_free(proxy);
}

static void stream_proxy_callback(void* callback_data, const void* chunk) {
  ProxyData* proxy = (ProxyData*)callback_data;

  _Bool is_final = 0;
  int status = proxy->is_final(chunk, &is_final);
  if (status != 0) {
    // The end of the stream cannot be seen: see above.
    proxy_note_failure(proxy, "litert_lm_stream_chunk_is_final", status);
    return;
  }
  if (proxy->pending_error == NULL) {
    const char* text = NULL;
    status = proxy->get_text(chunk, &text);
    if (status != 0) {
      proxy_note_failure(proxy, "litert_lm_stream_chunk_get_text", status);
    }
    const char* error_msg = NULL;
    if (status == 0) {
      status = proxy->get_error(chunk, &error_msg);
      if (status != 0) {
        proxy_note_failure(proxy, "litert_lm_stream_chunk_get_error", status);
      }
    }
    int has_error = status == 0 && error_msg != NULL && error_msg[0] != 0;
    const char* finish_reason = NULL;
    const char* stats_json = NULL;
    if (status == 0 && proxy->is_v2 && is_final && !has_error) {
      if (proxy->get_finish_reason != NULL) {
        status = proxy->get_finish_reason(chunk, &finish_reason);
        if (status != 0) {
          proxy_note_failure(proxy, "litert_lm_stream_chunk_get_finish_reason",
                             status);
        }
      }
      if (status == 0 && proxy->get_executor_stats_json != NULL) {
        status = proxy->get_executor_stats_json(chunk, &stats_json);
        if (status != 0) {
          proxy_note_failure(
              proxy, "litert_lm_stream_chunk_get_executor_stats_json", status);
        }
      }
    }
    if (status == 0) {
      // "No error" is an EMPTY string, and Dart treats any non-NULL error
      // pointer as a failed stream.
      int has_finish = proxy->is_v2 && is_final && !has_error &&
                       finish_reason != NULL && finish_reason[0] != 0;
      int has_stats = proxy->is_v2 && is_final && !has_error &&
                      stats_json != NULL && stats_json[0] != 0;
      char* text_copy = text != NULL ? proxy_dup(text) : NULL;
      char* error_copy = has_error ? proxy_dup(error_msg) : NULL;
      char* finish_copy = has_finish ? proxy_dup(finish_reason) : NULL;
      char* stats_copy = has_stats ? proxy_dup(stats_json) : NULL;
      if ((text != NULL && text_copy == NULL) ||
          (has_error && error_copy == NULL) ||
          (has_finish && finish_copy == NULL) ||
          (has_stats && stats_copy == NULL)) {
        PROXY_FREE(text_copy);
        PROXY_FREE(error_copy);
        PROXY_FREE(finish_copy);
        PROXY_FREE(stats_copy);
        proxy_note_failure(proxy, "out of memory copying a stream chunk", 0);
      } else if (has_error && !is_final) {
        // LiteRT-LM reported an error but has not ended the stream: hold it
        // until it does.
        PROXY_FREE(text_copy);
        proxy->pending_error = error_copy;
      } else {
        if (proxy->is_v2) {
          proxy->dart_callback_v2(proxy->dart_data, text_copy, is_final,
                                  error_copy, finish_copy, stats_copy);
        } else {
          proxy->dart_callback(proxy->dart_data, text_copy, is_final,
                               error_copy);
        }
        if (is_final) proxy_free(proxy);
        return;
      }
    }
  }
  // The stream has failed: drop the chunk, end it for Dart at the final one.
  if (is_final) proxy_end_failed(proxy);
}

static ProxyData* proxy_alloc(void* dart_data, ChunkGetTextFn get_text,
                              ChunkGetErrorFn get_error,
                              ChunkIsFinalFn is_final) {
  ProxyData* proxy = (ProxyData*)PROXY_MALLOC(sizeof(ProxyData));
  if (proxy == NULL) return NULL;
  memset(proxy, 0, sizeof *proxy);
  proxy->message = (char*)PROXY_MALLOC(kProxyMessageSize);
  if (proxy->message == NULL) {
    PROXY_FREE(proxy);
    return NULL;
  }
  proxy->dart_data = dart_data;
  proxy->get_text = get_text;
  proxy->get_error = get_error;
  proxy->is_final = is_final;
  return proxy;
}

// Returns the proxy to pass as LiteRT-LM's callback_data and, through
// out_proxy_fn, the callback to pass with it. Returns NULL, with
// *out_proxy_fn NULL too, for a missing argument or an allocation failure.
STREAM_PROXY_EXPORT
void* stream_proxy_create_v1(LiteRtLmStreamCallback dart_callback,
                             void* dart_data, ChunkGetTextFn get_text,
                             ChunkGetErrorFn get_error,
                             ChunkIsFinalFn is_final,
                             LiteRtLmChunkCallback* out_proxy_fn) {
  if (out_proxy_fn == NULL) return NULL;
  *out_proxy_fn = NULL;
  if (dart_callback == NULL || get_text == NULL || get_error == NULL ||
      is_final == NULL) {
    return NULL;
  }
  ProxyData* proxy = proxy_alloc(dart_data, get_text, get_error, is_final);
  if (proxy == NULL) return NULL;
  proxy->dart_callback = dart_callback;
  *out_proxy_fn = stream_proxy_callback;
  return proxy;
}

// C API 1.2.0 variant: also reads finish_reason and executor_stats_json on
// final chunks without an error. Either optional accessor may be NULL.
STREAM_PROXY_EXPORT
void* stream_proxy_create_v2(
    LiteRtLmStreamCallbackV2 dart_callback, void* dart_data,
    ChunkGetTextFn get_text, ChunkGetErrorFn get_error, ChunkIsFinalFn is_final,
    ChunkGetFinishReasonFn get_finish_reason,
    ChunkGetExecutorStatsJsonFn get_executor_stats_json,
    LiteRtLmChunkCallback* out_proxy_fn) {
  if (out_proxy_fn == NULL) return NULL;
  *out_proxy_fn = NULL;
  if (dart_callback == NULL || get_text == NULL || get_error == NULL ||
      is_final == NULL) {
    return NULL;
  }
  ProxyData* proxy = proxy_alloc(dart_data, get_text, get_error, is_final);
  if (proxy == NULL) return NULL;
  proxy->is_v2 = 1;
  proxy->dart_callback_v2 = dart_callback;
  proxy->get_finish_reason = get_finish_reason;
  proxy->get_executor_stats_json = get_executor_stats_json;
  *out_proxy_fn = stream_proxy_callback;
  return proxy;
}

// Frees a proxy LiteRT-LM never called back: the send it was made for was
// refused (send_message_stream returned non-OK). Never call it for a started
// send; that proxy is freed with its final chunk.
STREAM_PROXY_EXPORT
void stream_proxy_destroy_v1(void* proxy) {
  if (proxy != NULL) proxy_free((ProxyData*)proxy);
}

STREAM_PROXY_EXPORT
void stream_proxy_destroy_v2(void* proxy) {
  if (proxy != NULL) proxy_free((ProxyData*)proxy);
}

// Free a chunk or error string that was copied by the proxy.
STREAM_PROXY_EXPORT
void stream_proxy_free_string(char* str) {
  PROXY_FREE(str);
}

// Redirect stderr (and stdout) to a file at `path`. Used to capture native
// glog/abseil output on iOS/Android where we can't see process stderr from
// the Flutter test runner. Pass NULL to skip stdout redirect.
// Returns 0 on success, errno on failure.
STREAM_PROXY_EXPORT
int stream_proxy_redirect_stderr(const char* path) {
#ifdef _WIN32
  FILE* f = NULL;
  if (freopen_s(&f, path, "w", stderr) != 0) return 1;
  freopen_s(&f, path, "a", stdout);
  setvbuf(stderr, NULL, _IOLBF, 0);
  setvbuf(stdout, NULL, _IOLBF, 0);
  return 0;
#else
  // Append mode so multi-session test runs accumulate log instead of
  // truncating on every _ensureBindings call (different LiteRtLmFfiClient
  // instances each redirect to the same path).
  int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
  if (fd < 0) return 1;
  // Redirect both fd 1 (stdout) and fd 2 (stderr).
  dup2(fd, 1);
  dup2(fd, 2);
  close(fd);
  // Disable buffering so writes hit the file immediately.
  setvbuf(stderr, NULL, _IOLBF, 0);
  setvbuf(stdout, NULL, _IOLBF, 0);
  return 0;
#endif
}

// Load a shared library so its exports are visible to subsequent
// dlopen/LoadLibrary calls and to dlsym(RTLD_DEFAULT)-style lookups.
//
// POSIX: Dart's DynamicLibrary.open uses RTLD_LOCAL which hides symbols
// from other modules; we re-open with RTLD_GLOBAL so accelerator plugins
// can resolve LiteRt* symbols against the LiteRt C API at registration.
//
// Windows: there is no RTLD_GLOBAL. PE modules expose exports through
// the Loaded Modules list automatically, so the trick reduces to
// "load the DLL into the process before anyone else needs it" — which
// is what `LoadLibraryExA(LOAD_WITH_ALTERED_SEARCH_PATH)` does when
// given an absolute or bundle-relative path.
#ifdef _WIN32
#include <windows.h>
STREAM_PROXY_EXPORT
void* stream_proxy_load_global(const char* path) {
  // LOAD_WITH_ALTERED_SEARCH_PATH lets the loader resolve dependent DLLs
  // from the directory of `path` (i.e. the bundle dir) instead of just
  // the application directory — same effect as preloading on POSIX with
  // RTLD_GLOBAL: the module is now reachable by name for later loads.
  return (void*)LoadLibraryExA(path, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
}
#else
#include <dlfcn.h>
STREAM_PROXY_EXPORT
void* stream_proxy_load_global(const char* path) {
  return dlopen(path, RTLD_LAZY | RTLD_GLOBAL);
}
#endif

// ── ModelSync async-to-sync bridge ────────────────────────────────────────
// LiteRT-LM's ModelSync invokes LiteRtLmModelSyncRangeFetcherCallback
// synchronously on the calling C++ thread (worker isolate), while Dart's
// HttpClient and arbitrary user fetchers are async on the caller isolate.
// The callback invokes Dart's NativeCallable.listener and blocks on a condvar
// until the caller isolate invokes stream_proxy_model_sync_bridge_complete.
typedef void (*ModelSyncDartListenerFn)(uint64_t offset, uint64_t length,
                                        void* writer, void* bridge);
typedef int (*LiteRtLmModelSyncRangeFetcherFn)(uint64_t offset, uint64_t length,
                                               void* writer, void* user_data);

typedef struct {
  ModelSyncDartListenerFn listener;
  int done;
  int status;
#ifdef _WIN32
  CRITICAL_SECTION mutex;
  CONDITION_VARIABLE cond;
#else
  pthread_mutex_t mutex;
  pthread_cond_t cond;
#endif
} ModelSyncBridge;

static int stream_proxy_model_sync_callback(uint64_t offset, uint64_t length,
                                            void* writer, void* user_data) {
  ModelSyncBridge* bridge = (ModelSyncBridge*)user_data;
  if (bridge == NULL) return 13;  // kLiteRtLmStatusInternal
#ifdef _WIN32
  EnterCriticalSection(&bridge->mutex);
  bridge->done = 0;
  bridge->status = 13;
  LeaveCriticalSection(&bridge->mutex);
#else
  pthread_mutex_lock(&bridge->mutex);
  bridge->done = 0;
  bridge->status = 13;
  pthread_mutex_unlock(&bridge->mutex);
#endif

  bridge->listener(offset, length, writer, bridge);

  int status;
#ifdef _WIN32
  EnterCriticalSection(&bridge->mutex);
  while (!bridge->done) {
    SleepConditionVariableCS(&bridge->cond, &bridge->mutex, INFINITE);
  }
  status = bridge->status;
  LeaveCriticalSection(&bridge->mutex);
#else
  pthread_mutex_lock(&bridge->mutex);
  while (!bridge->done) {
    pthread_cond_wait(&bridge->cond, &bridge->mutex);
  }
  status = bridge->status;
  pthread_mutex_unlock(&bridge->mutex);
#endif
  return status;
}

STREAM_PROXY_EXPORT
void* stream_proxy_model_sync_bridge_create(
    ModelSyncDartListenerFn listener,
    LiteRtLmModelSyncRangeFetcherFn* out_callback) {
  if (out_callback == NULL) return NULL;
  *out_callback = NULL;
  if (listener == NULL) return NULL;
  ModelSyncBridge* bridge =
      (ModelSyncBridge*)PROXY_MALLOC(sizeof(ModelSyncBridge));
  if (bridge == NULL) return NULL;
  memset(bridge, 0, sizeof *bridge);
  bridge->listener = listener;
  bridge->status = 13;
#ifdef _WIN32
  InitializeCriticalSection(&bridge->mutex);
  InitializeConditionVariable(&bridge->cond);
#else
  if (pthread_mutex_init(&bridge->mutex, NULL) != 0) {
    PROXY_FREE(bridge);
    return NULL;
  }
  if (pthread_cond_init(&bridge->cond, NULL) != 0) {
    pthread_mutex_destroy(&bridge->mutex);
    PROXY_FREE(bridge);
    return NULL;
  }
#endif
  *out_callback = stream_proxy_model_sync_callback;
  return bridge;
}

STREAM_PROXY_EXPORT
void stream_proxy_model_sync_bridge_complete(void* bridge_ptr, int status) {
  if (bridge_ptr == NULL) return;
  ModelSyncBridge* bridge = (ModelSyncBridge*)bridge_ptr;
#ifdef _WIN32
  EnterCriticalSection(&bridge->mutex);
  bridge->status = status;
  bridge->done = 1;
  WakeAllConditionVariable(&bridge->cond);
  LeaveCriticalSection(&bridge->mutex);
#else
  pthread_mutex_lock(&bridge->mutex);
  bridge->status = status;
  bridge->done = 1;
  pthread_cond_broadcast(&bridge->cond);
  pthread_mutex_unlock(&bridge->mutex);
#endif
}

STREAM_PROXY_EXPORT
void stream_proxy_model_sync_bridge_destroy(void* bridge_ptr) {
  if (bridge_ptr == NULL) return;
  ModelSyncBridge* bridge = (ModelSyncBridge*)bridge_ptr;
#ifdef _WIN32
  DeleteCriticalSection(&bridge->mutex);
#else
  pthread_cond_destroy(&bridge->cond);
  pthread_mutex_destroy(&bridge->mutex);
#endif
  PROXY_FREE(bridge);
}
