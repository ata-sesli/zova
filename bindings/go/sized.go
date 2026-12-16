package zova

import "unsafe"

// readElement copies an element of a list the library allocated: the bytes
// inside the struct_size it set (include/zova.h, "Structs that can grow").
// Fields the element does not have are zero.
func readElement[T any](element *T) T {
	var out T
	size := min(uintptr(*(*uint32)(unsafe.Pointer(element))), unsafe.Sizeof(out))
	copy(unsafe.Slice((*byte)(unsafe.Pointer(&out)), size), unsafe.Slice((*byte)(unsafe.Pointer(element)), size))
	return out
}
