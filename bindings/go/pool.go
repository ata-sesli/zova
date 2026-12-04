package zova

/*
#include <stdlib.h>
#include "zova.h"
*/
import "C"

import (
	"context"
	"sync"
	"unsafe"
)

// PoolOptions controls a Pool. Every option applies to every handle.
type PoolOptions struct {
	// ReaderCount is the number of read-only reader handles, fixed for the
	// life of the pool. Zero selects 4; at most 64.
	ReaderCount uint32
	// WriterCount is the number of writer handles, fixed for the life of
	// the pool. Zero selects 1; at most 64. More than one needs a CWAL
	// database: on plain WAL OpenPool fails with StatusInvalidArgument.
	WriterCount uint32
	// ReadOnly opens every handle, the writer included, read-only.
	ReadOnly bool
	// BusyTimeoutMS is the SQLite busy timeout of every handle. Zero
	// selects 5000.
	BusyTimeoutMS uint32
	// Extensions selects previously trusted native bundles, loaded once
	// for every handle.
	Extensions ExtensionOptions
	// Plugins are plugins linked into this process.
	Plugins []LinkedPlugin
}

// Pool holds writer handles and read-only reader handles on one database
// file. It is safe for concurrent use by multiple goroutines.
//
// Reader and Writer check out a handle as a *DB that belongs to the caller
// until it calls Close on it; Close hands the handle back to the pool,
// rolling back a transaction still open on it. Reads on different readers
// run in parallel with each other and with the writers.
//
// On plain WAL the pool has one writer, and its Begin starts an immediate
// transaction. On CWAL a pool may have up to 64 writers. A writer's Begin is
// optimistic: it waits for nothing, and when another writer committed a
// change the transaction read or wrote first, a statement or Commit fails
// with StatusConflict until the transaction is rolled back. BeginImmediate
// reserves every member instead. Zova calls such as KVPut or PutVector
// reserve only the members they write, so writers on different members
// commit in parallel.
type Pool struct {
	// mu is held for reading around every native call on a live pool and
	// for writing by Close, so the native pool is not freed under a call.
	mu      sync.RWMutex
	ptr     *C.zova_pool
	readers chan struct{} // one token per free reader
	writers chan struct{} // one token per free writer
	done    chan struct{} // closed by Close
}

// OpenPool opens a pool on an existing database file. In-memory databases
// are refused: they belong to one connection.
func OpenPool(path string, options PoolOptions) (*Pool, error) {
	cPath, err := cString("path", path)
	if err != nil {
		return nil, err
	}
	defer freeCString(cPath)
	args, err := newExtensionCArgs(options.Extensions)
	if err != nil {
		return nil, err
	}
	defer args.free()
	var arena cArena
	defer arena.free()
	cPlugins := arena.plugins(options.Plugins)
	out := (**C.zova_pool)(C.calloc(1, C.size_t(unsafe.Sizeof(uintptr(0)))))
	defer C.free(unsafe.Pointer(out))
	message := newCMessage()
	defer freeCMessage(message)
	var flags C.uint32_t
	if options.ReadOnly {
		flags = C.ZOVA_OPEN_READ_ONLY
	}
	request := C.zova_pool_open_request{
		path: cPath, flags: flags, reader_count: C.uint32_t(options.ReaderCount),
		busy_timeout_ms:        C.uint32_t(options.BusyTimeoutMS),
		extension_bundle_paths: args.paths, extension_bundle_count: args.count,
		trust_store_path: args.trust, plugins: cPlugins, plugin_count: C.size_t(len(options.Plugins)),
		out_pool: out, out_error_message: message, writer_count: C.uint32_t(options.WriterCount),
	}
	if status := C.zova_pool_open(&request); status != C.ZOVA_OK {
		return nil, statusWithMessage(status, takeMessage(message))
	}
	if *out == nil {
		return nil, newError(StatusInvalidArgument, "Zova returned a nil pool handle")
	}
	pool := &Pool{ptr: *out, done: make(chan struct{})}
	var count C.uint32_t
	_ = C.zova_pool_reader_count(pool.ptr, &count)
	pool.readers = make(chan struct{}, int(count))
	for i := 0; i < int(count); i++ {
		pool.readers <- struct{}{}
	}
	_ = C.zova_pool_writer_count(pool.ptr, &count)
	pool.writers = make(chan struct{}, int(count))
	for i := 0; i < int(count); i++ {
		pool.writers <- struct{}{}
	}
	return pool, nil
}

// ReaderCount returns the number of reader handles.
func (p *Pool) ReaderCount() int {
	return cap(p.readers)
}

// WriterCount returns the number of writer handles.
func (p *Pool) WriterCount() int {
	return cap(p.writers)
}

// Reader checks out a free read-only reader, waiting until one is free, ctx
// is done, or the pool is closed. Close the returned DB to hand it back.
func (p *Pool) Reader(ctx context.Context) (*DB, error) {
	return p.checkout(ctx, p.readers, func(request *C.zova_pool_acquire_request) C.zova_status {
		return C.zova_pool_acquire_reader(request)
	})
}

// Writer checks out a free writer, waiting like Reader. Close the returned DB
// to hand it back.
func (p *Pool) Writer(ctx context.Context) (*DB, error) {
	return p.checkout(ctx, p.writers, func(request *C.zova_pool_acquire_request) C.zova_status {
		return C.zova_pool_acquire_writer(request)
	})
}

// checkout waits for a token in Go, where ctx can cancel the wait, and then
// takes the native handle the token stands for without waiting.
func (p *Pool) checkout(ctx context.Context, tokens chan struct{}, acquire func(*C.zova_pool_acquire_request) C.zova_status) (*DB, error) {
	if p == nil {
		return nil, closedError("pool")
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	select {
	case <-tokens:
	case <-p.done:
		return nil, closedError("pool")
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	out := (**C.zova_database)(C.calloc(1, C.size_t(unsafe.Sizeof(uintptr(0)))))
	defer C.free(unsafe.Pointer(out))
	err := p.withLive(func() error {
		request := C.zova_pool_acquire_request{pool: p.ptr, timeout_ms: 0, out_db: out}
		return poolStatus(acquire(&request))
	})
	if err != nil {
		tokens <- struct{}{}
		return nil, err
	}
	return &DB{
		ptr:        *out,
		pool:       p,
		poolTokens: tokens,
		statements: make(map[*Stmt]struct{}),
		writers:    make(map[*ObjectWriter]struct{}),
		readers:    make(map[*ObjectReader]struct{}),
		subs:       make(map[*Subscription]struct{}),
	}, nil
}

// release hands a checked-out handle back. DB.Close calls it after closing
// the handle's children, so the native release cannot be refused for them.
func (p *Pool) release(db *C.zova_database, tokens chan struct{}) C.zova_status {
	p.mu.RLock()
	request := C.zova_pool_release_request{pool: p.ptr, db: db}
	status := C.zova_pool_release(&request)
	p.mu.RUnlock()
	if status == C.ZOVA_OK {
		tokens <- struct{}{}
	}
	return status
}

// SetObjectCompression selects object compression on every handle. It fails
// with StatusMisuse while any handle is checked out.
func (p *Pool) SetObjectCompression(compression ObjectCompression) error {
	return p.withLive(func() error {
		request := C.zova_pool_set_object_compression_request{pool: p.ptr, compression: C.int(compression)}
		return poolStatus(C.zova_pool_set_object_compression(&request))
	})
}

// Close closes every handle of the pool. It fails with StatusMisuse while any
// handle is checked out or any PoolSubscription is open; checkouts waiting on
// the pool then fail.
func (p *Pool) Close() error {
	if p == nil {
		return closedError("pool")
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.ptr == nil {
		return closedError("pool")
	}
	if status := C.zova_pool_close(p.ptr); status == C.ZOVA_MISUSE {
		return newError(StatusMisuse, "every pool handle must be back in the pool and every pool subscription closed")
	} else if err := poolStatus(status); err != nil {
		return err
	}
	p.ptr = nil
	close(p.done)
	return nil
}

// PoolSubscription receives notifications committed on any handle of a pool.
// It keeps no handle checked out and is safe to use from several goroutines.
// Close it before closing the pool. Each subscription queues at most 1024
// notifications; older ones are dropped and counted in DroppedBefore.
type PoolSubscription struct {
	mu  sync.Mutex
	ptr *C.zova_subscription
}

// Listen subscribes to notifications committed on any handle of the pool.
func (p *Pool) Listen(channel string) (*PoolSubscription, error) {
	cChannel, err := cString("notification channel", channel)
	if err != nil {
		return nil, err
	}
	defer freeCString(cChannel)
	outRaw := (**C.zova_subscription)(C.calloc(1, C.size_t(unsafe.Sizeof(uintptr(0)))))
	defer C.free(unsafe.Pointer(outRaw))
	err = p.withLive(func() error {
		request := C.zova_pool_listen_request{pool: p.ptr, channel: cChannel, out_subscription: outRaw}
		return statusWithMessage(C.zova_pool_listen(&request), "")
	})
	if err != nil {
		return nil, err
	}
	if *outRaw == nil {
		return nil, newError(StatusInvalidArgument, "Zova returned a nil subscription handle")
	}
	return &PoolSubscription{ptr: *outRaw}, nil
}

// TryReceive returns the oldest queued notification, or nil when none is
// queued.
func (s *PoolSubscription) TryReceive() (*Notification, error) {
	if s == nil {
		return nil, closedError("subscription")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ptr == nil {
		return nil, closedError("subscription")
	}
	return receiveNotification(s.ptr, func(status C.zova_status) error {
		return statusWithMessage(status, "")
	})
}

// Close closes the subscription.
func (s *PoolSubscription) Close() error {
	if s == nil {
		return closedError("subscription")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ptr == nil {
		return closedError("subscription")
	}
	if err := statusWithMessage(C.zova_subscription_close(s.ptr), ""); err != nil {
		return err
	}
	s.ptr = nil
	return nil
}

func (p *Pool) withLive(fn func() error) error {
	if p == nil {
		return closedError("pool")
	}
	p.mu.RLock()
	defer p.mu.RUnlock()
	if p.ptr == nil {
		return closedError("pool")
	}
	return fn()
}

func poolStatus(status C.zova_status) error {
	switch status {
	case C.ZOVA_OK:
		return nil
	case C.ZOVA_MISUSE:
		return newError(StatusMisuse, "every pool handle must be back in the pool")
	default:
		return statusWithMessage(status, "")
	}
}
