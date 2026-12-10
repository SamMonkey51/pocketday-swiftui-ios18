//go:build ios && cgo

package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"encoding/json"
	"unsafe"
)

//export VDVoiceCall
func VDVoiceCall(request *C.char) *C.char {
	var req mobileRequest
	reply := map[string]any{}
	if err := json.Unmarshal([]byte(C.GoString(request)), &req); err != nil {
		reply["error"] = "请求格式错误"
	} else if data, err := mobileCall(req); err != nil {
		reply["error"] = safeSessionError(err)
	} else {
		reply["data"] = data
	}
	encoded, err := json.Marshal(reply)
	if err != nil {
		return C.CString(`{"error":"无法读取响应"}`)
	}
	return C.CString(string(encoded))
}

//export VDVoiceFree
func VDVoiceFree(ptr *C.char) {
	C.free(unsafe.Pointer(ptr))
}
