package zova

/*
#include "zova.h"
*/
import "C"

import (
	"fmt"
	"slices"
	"unsafe"
)

// UnknownCodeError reports a code this binding does not know, from a newer
// native library, where the value cannot be used without knowing it. The
// native call itself completed: what it changed stays changed. It is not an
// *Error, so it carries no status and is never a prepare's "no" vote
// (IsDefinitelyNotPrepared).
//
// A value that only informs is returned as it is instead: a number that is
// none of its type's constants.
type UnknownCodeError struct {
	// What names the kind of code, such as "prepared outcome".
	What string
	Code int64
}

func (e *UnknownCodeError) Error() string {
	return fmt.Sprintf("unknown %s code %d from the native library; the native call completed", e.What, e.Code)
}

// knownCode returns value if it is one of known, and an *UnknownCodeError
// otherwise.
func knownCode[T ~int | ~uint32](what string, value T, known ...T) (T, error) {
	if slices.Contains(known, value) {
		return value, nil
	}
	var zero T
	return zero, &UnknownCodeError{What: what, Code: int64(value)}
}

func decodeStep(code int) (Step, error) {
	return knownCode("step result", Step(code), StepRow, StepDone)
}

func decodeColumnType(code int) (ColumnType, error) {
	return knownCode("column type", ColumnType(code), ColumnInteger, ColumnFloat, ColumnText, ColumnBlob, ColumnNull)
}

func decodeFormatCompatibility(code int) (FormatCompatibility, error) {
	return knownCode("format compatibility", FormatCompatibility(code),
		FormatCurrent, FormatMigratable, FormatUnsupportedLegacy, FormatUnsupportedFuture)
}

func decodeCommitProtocol(code uint32) (CommitProtocol, error) {
	return knownCode("commit protocol", CommitProtocol(code), CommitProtocolCWAL, CommitProtocolPlainWAL)
}

func decodeStoreRole(code uint32) (StoreRole, error) {
	return knownCode("store kind", StoreRole(code), StoreRoleObject, StoreRoleVector, StoreRoleGraph)
}

// decodePreparedOutcome never turns an unknown code into
// PreparedOutcomeUnknown, which a coordinator reads as "not prepared".
func decodePreparedOutcome(code uint32) (PreparedOutcome, error) {
	return knownCode("prepared outcome", PreparedOutcome(code),
		PreparedOutcomeUnknown, PreparedOutcomePrepared, PreparedOutcomeCommitted, PreparedOutcomeAborted)
}

// decodePreparedTokenState never turns an unknown code into
// PreparedTokenNotReplicated, which would drop the wait.
func decodePreparedTokenState(code uint32) (PreparedTokenState, error) {
	return knownCode("prepared token state", PreparedTokenState(code),
		PreparedTokenNotReplicated, PreparedTokenAvailable, PreparedTokenUnavailable)
}

func decodeTrackingRowState(code uint32) (TrackingRowState, error) {
	return knownCode("tracking row state", TrackingRowState(code), TrackingRowNotRead, TrackingRowPresent, TrackingRowDeleted)
}

func decodeVectorMetric(code int) (VectorMetric, error) {
	return knownCode("vector metric", VectorMetric(code), VectorMetricCosine, VectorMetricL2, VectorMetricDot)
}

func decodeVectorElementType(code int) (VectorElementType, error) {
	return knownCode("vector element type", VectorElementType(code), VectorElementTypeF32, VectorElementTypeF16, VectorElementTypeI8)
}

func decodeGraphTargetType(code int) (GraphTargetType, error) {
	return knownCode("graph target type", GraphTargetType(code), GraphTargetNone, GraphTargetRecord, GraphTargetObject,
		GraphTargetObjectChunk, GraphTargetVector, GraphTargetEntity, GraphTargetFact, GraphTargetConcept, GraphTargetExternal)
}

// sqlValue returns a value as nil, int64, float64, string or []byte.
func sqlValue(valueType int, integer int64, float float64, data unsafe.Pointer, length int) (any, error) {
	switch valueType {
	case C.ZOVA_SQL_VALUE_NULL:
		return nil, nil
	case C.ZOVA_SQL_VALUE_INTEGER:
		return integer, nil
	case C.ZOVA_SQL_VALUE_FLOAT:
		return float, nil
	case C.ZOVA_SQL_VALUE_TEXT:
		return C.GoStringN((*C.char)(data), C.int(length)), nil
	case C.ZOVA_SQL_VALUE_BLOB:
		return C.GoBytes(data, C.int(length)), nil
	}
	return nil, &UnknownCodeError{What: "SQL value type", Code: int64(valueType)}
}

func sqlValues(raw *C.zova_sql_value, length C.size_t) ([]any, error) {
	if length == 0 || raw == nil {
		return []any{}, nil
	}
	values := make([]any, int(length))
	for i, value := range unsafe.Slice(raw, int(length)) {
		var err error
		values[i], err = sqlValue(int(value.value_type), int64(value.int64_value), float64(value.double_value),
			unsafe.Pointer(value.data), int(value.data_len))
		if err != nil {
			return nil, err
		}
	}
	return values, nil
}
