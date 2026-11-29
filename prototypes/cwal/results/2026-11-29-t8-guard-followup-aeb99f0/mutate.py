import sys
"""Applies one named mutation of the guard and reset logic to
src/cwal/cwal.zig (run from the repository root). mutate.sh runs each and
expects zig build test-cwal -Dexperimental-cwal (with and without test
hooks) to fail. The first eight are those of 2026-11-29-t8-guard-qual-1db198f,
adapted to the production path; then the follow-up's (statement-end
release, guard without resets, cap by default, refusal fault ignored), and
the production path's (guard connection closed for holdAlone, resets and
guard enabled without test hooks)."""
p='src/cwal/cwal.zig'; s=open(p).read()
m=sys.argv[1]
R={
 'no-unlock-release': ('''offset >= wal_read_lock0 and offset < wal_read_lock0 + 5 and !cn.in_commit and !cn.write_locked[f.member])
        {
            cn.releaseGuard();''','''offset >= wal_read_lock0 and offset < wal_read_lock0 + 5 and !cn.in_commit and !cn.write_locked[f.member])
        {
            if (false) cn.releaseGuard();'''),
 'no-restart-filter': ('and !cn.in_commit and !cn.write_locked[f.member])','and true)'),
 'no-ckpt-release': ('if (cn.role == .writer) cn.releaseGuard();','if (false) cn.releaseGuard();'),
 'no-temp-release': ('''            conn.in_commit = false;
            conn.releaseGuard();
            return 0;''','''            conn.in_commit = false;
            return 0;'''),
 'no-phase-two-release': ('''        conn.stats.commits += 1;
        conn.releaseGuard();''','''        conn.stats.commits += 1;'''),
 'no-rollback-release': ('defer conn.releaseGuard();\n        if (!conn.in_commit) return;','if (!conn.in_commit) return;'),
 'no-snapshot': ('break :blk c.sqlite3_snapshot_open(gc.db, gc.schemas[m].ptr, &snapshot) == c.SQLITE_OK;','_ = &snapshot;\n                break :blk true;'),
 'no-guard-skip': ('''                if (conn.guarded[m]) {
                    guarded = true;
                    continue;
                }''','''                if (conn.guarded[m]) {
                    guarded = true;
                }'''),
 'no-statement-release': ('if (conn.role == .writer and c.sqlite3_get_autocommit(conn.db) != 0) conn.releaseGuard();','if (false) conn.releaseGuard();'),
 'guard-without-reset': ('return guard == .on and reset != .off;','return guard == .on;'),
 'cap-by-default': ('if (cap != 0 and @as(u64, walFrames(f))','if (@as(u64, walFrames(f))'),
 'refuse-ignored': ('if (hooks and experiment.reset_refuse) {','if (false) {'),
 'no-hold-close': ('''        // The writer's own guard connection shares `-alive` too.
        conn.closeGuard();
''',''),
 'guard-hooks-only': ('defer if (!hooks or experiment.guardActive()) conn.acquireGuard();','defer if (hooks and experiment.guardActive()) conn.acquireGuard();'),
 'reset-hooks-only': ('const mode: experiment.Reset = if (hooks) experiment.reset else .pending;','const mode: experiment.Reset = if (hooks) experiment.reset else .off;'),
}
a,b=R[m]; assert s.count(a)==1,(m,s.count(a)); open(p,'w').write(s.replace(a,b))
