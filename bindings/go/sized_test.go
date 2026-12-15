package zova

import (
	"testing"
	"unsafe"
)

func TestReadElementStaysInsideItsSize(t *testing.T) {
	type element struct {
		structSize uint32
		state      uint32
		addedLater uint64
	}
	stored := element{structSize: uint32(unsafe.Sizeof(element{})), state: 3, addedLater: 9}
	if got := readElement(&stored); got != stored {
		t.Fatalf("a whole element = %+v", got)
	}
	// From a library without the last field: what follows is not the element's.
	stored.structSize = 8
	if got := readElement(&stored); got.state != 3 || got.addedLater != 0 {
		t.Fatalf("an element without the last field = %+v", got)
	}
	// From a library whose element is larger.
	stored.structSize = 64
	if got := readElement(&stored); got != stored {
		t.Fatalf("a larger element = %+v", got)
	}
}
