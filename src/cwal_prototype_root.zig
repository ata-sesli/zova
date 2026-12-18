//! Module root of `prototypes/cwal`'s `-Dimpl=integrated` build. CWAL's
//! sources import Zova's (`src/cwal/repl_history.zig` imports
//! `../replication_format.zig`), so the module's root must be `src/`, not
//! `src/cwal/`. Not part of Zova's package.

pub const integrated = @import("cwal/cwal.zig");
