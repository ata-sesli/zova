package zova

import (
	"bytes"
	"errors"
	"strings"
	"testing"
	"unsafe"
)

// checkCodes decodes every known value to itself, and an injected unknown code
// to an error that keeps the number and is no operation failure.
func checkCodes[T ~int | ~uint32, C int | uint32](t *testing.T, what string, decode func(C) (T, error), known ...T) {
	t.Helper()
	for _, want := range known {
		if got, err := decode(C(want)); err != nil || got != want {
			t.Errorf("%s %d: got %d, %v", what, want, got, err)
		}
	}
	_, err := decode(77)
	wantUnknownCode(t, err, what, 77)
}

func wantUnknownCode(t *testing.T, err error, what string, code int64) {
	t.Helper()
	var unknown *UnknownCodeError
	if !errors.As(err, &unknown) || unknown.What != what || unknown.Code != code {
		t.Fatalf("unknown %s: %v", what, err)
	}
	if !strings.Contains(err.Error(), "the native call completed") {
		t.Errorf("unknown %s does not say the call completed: %v", what, err)
	}
	var failure *Error
	if errors.As(err, &failure) || IsDefinitelyNotPrepared(err) {
		t.Errorf("unknown %s looks like a failed operation: %v", what, err)
	}
}

func TestUnknownCodesAreErrors(t *testing.T) {
	checkCodes(t, "step result", decodeStep, StepRow, StepDone)
	checkCodes(t, "column type", decodeColumnType, ColumnInteger, ColumnFloat, ColumnText, ColumnBlob, ColumnNull)
	checkCodes(t, "format compatibility", decodeFormatCompatibility,
		FormatCurrent, FormatMigratable, FormatUnsupportedLegacy, FormatUnsupportedFuture)
	checkCodes(t, "commit protocol", decodeCommitProtocol, CommitProtocolCWAL, CommitProtocolPlainWAL)
	checkCodes(t, "store kind", decodeStoreRole, StoreRoleObject, StoreRoleVector, StoreRoleGraph)
	checkCodes(t, "prepared outcome", decodePreparedOutcome,
		PreparedOutcomeUnknown, PreparedOutcomePrepared, PreparedOutcomeCommitted, PreparedOutcomeAborted)
	checkCodes(t, "prepared token state", decodePreparedTokenState,
		PreparedTokenNotReplicated, PreparedTokenAvailable, PreparedTokenUnavailable)
	checkCodes(t, "tracking row state", decodeTrackingRowState, TrackingRowNotRead, TrackingRowPresent, TrackingRowDeleted)
	checkCodes(t, "vector metric", decodeVectorMetric, VectorMetricCosine, VectorMetricL2, VectorMetricDot)
	checkCodes(t, "vector element type", decodeVectorElementType, VectorElementTypeF32, VectorElementTypeF16, VectorElementTypeI8)
	checkCodes(t, "graph target type", decodeGraphTargetType, GraphTargetNone, GraphTargetRecord, GraphTargetObject,
		GraphTargetObjectChunk, GraphTargetVector, GraphTargetEntity, GraphTargetFact, GraphTargetConcept, GraphTargetExternal)
}

func TestUnknownSQLValueTypeIsNotNull(t *testing.T) {
	data := []byte("ab")
	decode := func(valueType int) (any, error) {
		return sqlValue(valueType, 7, 0.5, unsafe.Pointer(&data[0]), len(data))
	}
	for valueType, want := range map[int]any{0: nil, 1: int64(7), 2: 0.5, 3: "ab"} {
		if got, err := decode(valueType); err != nil || got != want {
			t.Errorf("value type %d: got %v, %v", valueType, got, err)
		}
	}
	if got, err := decode(4); err != nil || !bytes.Equal(got.([]byte), data) {
		t.Errorf("blob: got %v, %v", got, err)
	}
	_, err := decode(77)
	wantUnknownCode(t, err, "SQL value type", 77)
}

func TestNamesOfUnknownCodesKeepTheNumber(t *testing.T) {
	for compatibility, want := range map[FormatCompatibility]string{
		FormatCurrent: "current", FormatMigratable: "migratable", FormatUnsupportedLegacy: "unsupported_legacy",
		FormatUnsupportedFuture: "unsupported_future", 77: "unknown(77)",
	} {
		if got := FormatCompatibilityName(compatibility); got != want {
			t.Errorf("compatibility %d: got %q, want %q", compatibility, got, want)
		}
	}
	for protocol, want := range map[CommitProtocol]string{
		CommitProtocolCWAL: "cwal", CommitProtocolPlainWAL: "plain_wal", 77: "unknown(77)",
	} {
		if got := protocol.String(); got != want {
			t.Errorf("protocol %d: got %q, want %q", uint32(protocol), got, want)
		}
	}
}

func TestUnknownStatusStaysAnErrorWithItsNumber(t *testing.T) {
	err := error(&Error{Status: 999})
	var failure *Error
	if !errors.As(err, &failure) || failure.Status != 999 || IsDefinitelyNotPrepared(err) {
		t.Fatalf("unknown status: %v", err)
	}
}
