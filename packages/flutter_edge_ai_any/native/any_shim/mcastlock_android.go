//go:build android

package main

/*
#cgo LDFLAGS: -ldl
#include <dlfcn.h>
#include <jni.h>
#include <stdio.h>
#include <string.h>

// JNI_GetCreatedJavaVMs is public NDK API from API 31 (libnativehelper,
// LIBNATIVEHELPER_S). It is looked up at run time, never linked, so the
// library still loads on API 24-30, where the lock is "unavailable".
typedef jint (*any_get_vms_fn)(JavaVM **, jsize, jsize *);

static JavaVM *any_vm;
static jobject any_lock; // global ref to the WifiManager.MulticastLock

enum { ANY_LOCK_OK = 0, ANY_LOCK_FAILED = 1, ANY_LOCK_UNAVAILABLE = 2 };

// any_exc describes and clears the pending exception.
static void any_exc(JNIEnv *env, const char *where, char *err, int n) {
	jthrowable t = (*env)->ExceptionOccurred(env);
	(*env)->ExceptionClear(env);
	const char *msg = NULL;
	jstring s = NULL;
	if (t) {
		jclass c = (*env)->FindClass(env, "java/lang/Object");
		if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
		jmethodID m = c ? (*env)->GetMethodID(env, c, "toString", "()Ljava/lang/String;") : NULL;
		if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
		if (m) s = (jstring)(*env)->CallObjectMethod(env, t, m);
		if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
		if (s) msg = (*env)->GetStringUTFChars(env, s, NULL);
	}
	snprintf(err, n, "%s: %s", where, msg ? msg : "exception");
	if (msg) (*env)->ReleaseStringUTFChars(env, s, msg);
}

#define ANY_CHK(where) \
	if ((*env)->ExceptionCheck(env)) { any_exc(env, where, err, n); goto out; }

static int any_vm_get(char *err, int n) {
	if (any_vm) return ANY_LOCK_OK;
	void *h = dlopen("libnativehelper.so", RTLD_NOW);
	if (!h) { snprintf(err, n, "dlopen libnativehelper.so: %s", dlerror()); return ANY_LOCK_UNAVAILABLE; }
	any_get_vms_fn f = (any_get_vms_fn)dlsym(h, "JNI_GetCreatedJavaVMs");
	if (!f) { snprintf(err, n, "no JNI_GetCreatedJavaVMs (API < 31)"); return ANY_LOCK_UNAVAILABLE; }
	JavaVM *vms[1];
	jsize cnt = 0;
	if (f(vms, 1, &cnt) != JNI_OK || cnt < 1) { snprintf(err, n, "no JavaVM in this process"); return ANY_LOCK_UNAVAILABLE; }
	any_vm = vms[0];
	return ANY_LOCK_OK;
}

// any_lock_op runs on a locked OS thread: attaches it when it is not
// attached, and detaches before returning when it attached it here.
// op 1 acquires (creating the lock once), op 0 releases.
static int any_lock_op(int op, char *err, int n) {
	int rc = any_vm_get(err, n);
	if (rc != ANY_LOCK_OK) return rc;
	JNIEnv *env = NULL;
	int attached = 0;
	jint st = (*any_vm)->GetEnv(any_vm, (void **)&env, JNI_VERSION_1_6);
	if (st == JNI_EDETACHED) {
		if ((*any_vm)->AttachCurrentThread(any_vm, &env, NULL) != JNI_OK) {
			snprintf(err, n, "AttachCurrentThread failed");
			return ANY_LOCK_FAILED;
		}
		attached = 1;
	} else if (st != JNI_OK) {
		snprintf(err, n, "GetEnv: %d", (int)st);
		return ANY_LOCK_FAILED;
	}
	rc = ANY_LOCK_FAILED;
	if ((*env)->PushLocalFrame(env, 16) != 0) {
		// OutOfMemoryError pending; no frame to pop.
		any_exc(env, "PushLocalFrame", err, n);
		if (attached) (*any_vm)->DetachCurrentThread(any_vm);
		return ANY_LOCK_FAILED;
	}
	if (op == 1 && !any_lock) {
		jclass at = (*env)->FindClass(env, "android/app/ActivityThread"); ANY_CHK("FindClass ActivityThread");
		jmethodID ca = (*env)->GetStaticMethodID(env, at, "currentApplication", "()Landroid/app/Application;"); ANY_CHK("currentApplication");
		jobject app = (*env)->CallStaticObjectMethod(env, at, ca); ANY_CHK("currentApplication()");
		if (!app) { snprintf(err, n, "no application (ActivityThread.currentApplication() is null)"); goto out; }
		jclass ctxc = (*env)->FindClass(env, "android/content/Context"); ANY_CHK("FindClass Context");
		jmethodID gss = (*env)->GetMethodID(env, ctxc, "getSystemService", "(Ljava/lang/String;)Ljava/lang/Object;"); ANY_CHK("getSystemService");
		jstring wifi = (*env)->NewStringUTF(env, "wifi"); ANY_CHK("NewStringUTF");
		jobject wm = (*env)->CallObjectMethod(env, app, gss, wifi); ANY_CHK("getSystemService(wifi)");
		if (!wm) { snprintf(err, n, "no WifiManager"); goto out; }
		jclass wmc = (*env)->FindClass(env, "android/net/wifi/WifiManager"); ANY_CHK("FindClass WifiManager");
		jmethodID cml = (*env)->GetMethodID(env, wmc, "createMulticastLock", "(Ljava/lang/String;)Landroid/net/wifi/WifiManager$MulticastLock;"); ANY_CHK("createMulticastLock");
		jstring tag = (*env)->NewStringUTF(env, "flutter_edge_ai_any"); ANY_CHK("NewStringUTF");
		jobject lk = (*env)->CallObjectMethod(env, wm, cml, tag); ANY_CHK("createMulticastLock()");
		jclass lc = (*env)->FindClass(env, "android/net/wifi/WifiManager$MulticastLock"); ANY_CHK("FindClass MulticastLock");
		jmethodID src = (*env)->GetMethodID(env, lc, "setReferenceCounted", "(Z)V"); ANY_CHK("setReferenceCounted");
		(*env)->CallVoidMethod(env, lk, src, JNI_FALSE); ANY_CHK("setReferenceCounted()");
		any_lock = (*env)->NewGlobalRef(env, lk);
		if (!any_lock) { snprintf(err, n, "NewGlobalRef failed"); goto out; }
	}
	if (any_lock) {
		jclass lc = (*env)->FindClass(env, "android/net/wifi/WifiManager$MulticastLock"); ANY_CHK("FindClass MulticastLock");
		jmethodID m = (*env)->GetMethodID(env, lc, op == 1 ? "acquire" : "release", "()V"); ANY_CHK(op == 1 ? "acquire" : "release");
		(*env)->CallVoidMethod(env, any_lock, m); ANY_CHK(op == 1 ? "acquire()" : "release()");
	}
	rc = ANY_LOCK_OK;
out:
	(*env)->PopLocalFrame(env, NULL);
	if (attached) (*any_vm)->DetachCurrentThread(any_vm);
	return rc;
}
*/
import "C"

import (
	"errors"
	"runtime"
	"unsafe"
)

// jniLockLayer takes the lock through JNI from Go: JavaVM from
// libnativehelper, the Context from ActivityThread.currentApplication()
// (a hidden API on the "unsupported" list, allowed for every targetSdk),
// then WifiManager.createMulticastLock("flutter_edge_ai_any") with
// setReferenceCounted(false). The manifest permission
// CHANGE_WIFI_MULTICAST_STATE comes from this package's Android library.
type jniLockLayer struct{}

func (jniLockLayer) acquire() error { return jniLockOp(1) }
func (jniLockLayer) release() error { return jniLockOp(0) }

func jniLockOp(op int) error {
	// JNI only on a locked OS thread, attached for the call and detached
	// (when attached here) before the thread is unlocked. multicastLock
	// runs one call at a time (its one worker goroutine), so any_vm and
	// any_lock are never written by two threads at once.
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	buf := make([]byte, 512)
	rc := C.any_lock_op(C.int(op), (*C.char)(unsafe.Pointer(&buf[0])), C.int(len(buf)))
	msg := C.GoString((*C.char)(unsafe.Pointer(&buf[0])))
	switch rc {
	case C.ANY_LOCK_OK:
		return nil
	case C.ANY_LOCK_UNAVAILABLE:
		return errLockUnavailable{reason: msg}
	default:
		return errors.New(msg)
	}
}

var platformLockLayer lockLayer = jniLockLayer{}
