import sys
"""Applies one named mutation of the guard lifetime and guard logic to
src/cwal/cwal.zig (run from the repository root). mutate.sh runs each
and expects zig build test-cwal -Dexperimental-cwal to fail."""
p='src/cwal/cwal.zig'; s=open(p).read()
m=sys.argv[1]
R={
 'no-unlock-release': ('''offset >= wal_read_lock0 and offset < wal_read_lock0 + 5 and !cn.in_commit and !cn.write_locked[f.member])
        {
            cn.releaseGuard();''','''offset >= wal_read_lock0 and offset < wal_read_lock0 + 5 and !cn.in_commit and !cn.write_locked[f.member])
        {
            if (false) cn.releaseGuard();'''),
 'no-restart-filter': ('and !cn.in_commit and !cn.write_locked[f.member])','and true)'),
 'no-ckpt-release': ('if (hooks and cn.role == .writer) cn.releaseGuard();','if (false) cn.releaseGuard();'),
 'no-temp-release': ('''            conn.in_commit = false;
            if (hooks) conn.releaseGuard();
            return 0;''','''            conn.in_commit = false;
            return 0;'''),
 'no-phase-two-release': ('''        conn.stats.commits += 1;
        if (hooks) conn.releaseGuard();''','''        conn.stats.commits += 1;'''),
 'no-rollback-release': ('defer if (hooks) conn.releaseGuard();\n        if (!conn.in_commit) return;','if (!conn.in_commit) return;'),
 'no-snapshot': ('if (c.sqlite3_snapshot_open(gc.db, gc.schemas[m].ptr, &snapshot) == c.SQLITE_OK) {','if (true) { _ = &snapshot;'),
 'no-guard-skip': ('''                if (hooks and conn.guarded[m]) {
                    guarded = true;
                    continue;
                }''','''                if (hooks and conn.guarded[m]) {
                    guarded = true;
                }'''),
}
a,b=R[m]; assert s.count(a)==1,(m,s.count(a)); open(p,'w').write(s.replace(a,b))
