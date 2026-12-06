//go:build android

package main

/*
#cgo LDFLAGS: -llog
#include <android/log.h>
#include <stdlib.h>
*/
import "C"

import "unsafe"

var logTag = C.CString("flutter_edge_ai_any")

func androidLog(prio C.int, msg string) {
	cs := C.CString(msg)
	defer C.free(unsafe.Pointer(cs))
	C.__android_log_write(prio, logTag, cs)
}

// platformLog writes a debug line to logcat (an app's stderr is not
// logcat).
func platformLog(msg string) { androidLog(C.ANDROID_LOG_INFO, msg) }

// discoveryPlatformLog writes a discovery warning to logcat: the SDK's
// logger writes to stderr at level error, so its warnings never reach it.
func discoveryPlatformLog(msg string) { androidLog(C.ANDROID_LOG_WARN, msg) }
