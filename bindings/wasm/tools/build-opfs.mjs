// The adapter wraps the same bundled SQLite linked with Zova. --spike retains
// the isolated OPFS integration harness without adding test exports to packages.
import { readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { resolve, join } from "node:path";
const spike = process.argv[5] === "--spike";
if (process.argv.length !== (spike ? 6 : 5)) throw new Error("usage: build-opfs.mjs <sqlite-source> <output> <cache-directory> [--spike]");
const [source, output, core] = process.argv.slice(2,5).map(x => resolve(x));
const root = resolve(import.meta.dir, "../../..");
const formatVersion = readFileSync(join(root, "src/version.zig"), "utf8")
  .match(/^pub const format_version = "([1-9][0-9]*)";$/m)?.[1];
if (!formatVersion) throw new Error("Could not read the canonical Zova storage format");
mkdirSync(output, { recursive: true });
const wasm = join(source, "ext/wasm");
const run = (args) => {
  const result = Bun.spawnSync(args, { stdout: "inherit", stderr: "inherit" });
  if (result.exitCode !== 0) throw new Error(`Command failed: ${args[0]}`);
};
const sqlite = join(root, "vendor/sqlite3.53.4");
const sourceId = readFileSync(join(source, "manifest.uuid"), "utf8").trim();
if (readFileSync(join(source, "VERSION"), "utf8").trim() !== "3.53.4" ||
    !readFileSync(join(sqlite, "sqlite3.h"), "utf8").includes(sourceId) || sourceId.length !== 64)
  throw new Error("SQLite adapter source must match the bundled 3.53.4 source ID");
const emcc = process.env.EMCC || "emcc";
if (Bun.spawnSync([emcc,"-dumpversion"]).stdout.toString().trim().replace(/-git$/, "") !==
    readFileSync(join(root,"bindings/wasm/emscripten-version.txt"),"utf8").trim()) throw new Error("Pinned Emscripten required");
run(["cc", "-O0", join(wasm, "libcmpp.c"), join(sqlite, "sqlite3.c"), "-I" + sqlite,
  "-DSQLITE_OMIT_LOAD_EXTENSION", "-DSQLITE_THREADSAFE=0", '-DCMPP_DEFAULT_DELIM="//#"',
  "-DCMPP_MAIN", "-DCMPP_OMIT_D_MODULE", "-DCMPP_OMIT_D_PIPE", "-o", join(output, "c-pp")]);
const inputs = ["api/sqlite3-api-prologue.js", "common/whwasmutil.js", "jaccwabyt/jaccwabyt.js",
  "api/sqlite3-api-glue.c-pp.js", "api/sqlite3-vfs-helper.c-pp.js", "api/sqlite3-vfs-opfs-sahpool.c-pp.js"];
let glue = "Module.zovaOpfsBootstrap = async function() {\n";
for (const [index, input] of inputs.entries()) {
  const dest = join(output, `glue-${index}.js`);
  run([join(output, "c-pp"), "-o", dest, "-Dtarget=esm", join(wasm, input)]);
  let text = readFileSync(dest, "utf8");
  if (input.endsWith("sqlite3-vfs-opfs-sahpool.c-pp.js")) {
    const cleanup = "await thePool.removeVfs().catch(()=>{});";
    if (text.split(cleanup).length !== 2) throw new Error("Upstream failure cleanup changed; review required");
    text = text.replace(cleanup, "try { thePool.releaseAccessHandles(); } catch {} /* Preserve files on failed initialization. */");
    // The dedicated worker owns this pool exclusively. Report its actual lock
    // state so a new worker can recognize an abandoned rollback journal.
    const reservedLock = "      wasm.poke32(pOut, 1);";
    if (text.split(reservedLock).length !== 2) throw new Error("Upstream reserved-lock check changed; review required");
    text = text.replace(reservedLock,
      "      const file = pool.getOFileForS3File(pFile);\n" +
      "      wasm.poke32(pOut, file.lockType >= capi.SQLITE_LOCK_RESERVED ? 1 : 0);");
  }
  glue += text + "\n";
}
glue += "return globalThis.sqlite3ApiBootstrap({exports: wasmExports, memory: wasmMemory});\n};\n";
writeFileSync(join(output, "post.js"), glue);
run([join(output, "c-pp"), "-Dbare-bones", "-o", join(output, "exports.txt"), join(wasm, "api/EXPORTED_FUNCTIONS.c-pp")]);
const exports = readFileSync(join(output, "exports.txt"), "utf8").split(/\s+/).filter(Boolean);
writeFileSync(join(output, "exports.json"), JSON.stringify(exports));
const env = Bun.spawnSync(["zig", "env"], { stdout: "pipe" });
const zigLib = env.stdout.toString().match(/\.lib_dir = "([^"]+)"/)[1];
const translated = Bun.spawnSync(["zig", "translate-c", "-target", "wasm32-emscripten", "-O", "ReleaseSafe", "-lc",
  "-I" + sqlite, join(sqlite, "sqlite3.h")], { stdout: Bun.file(join(core, "sqlite_c.zig")), stderr: "inherit" });
if (translated.exitCode !== 0) throw new Error("SQLite header translation failed");
run(["zig", "build-lib", "-ofmt=c", "-O", "ReleaseSafe", "-target", "wasm32-emscripten", "-fsingle-threaded",
  "-I" + sqlite, "-lc", "-femit-bin=" + join(output,"zova_c.c"),
  "--cache-dir", join(core,"zig-cache"), "--global-cache-dir", join(core,"zig-global-cache"),
  "--dep", "zova", "-Mroot=" + join(root,spike ? "bindings/wasm/tests/opfs-root.zig" : "bindings/wasm/native/opfs-root.zig"),
  "-I" + sqlite, "--dep", "zova_build_options", "--dep", "sqlite_c", "-Mzova=" + join(root,"src/c_api.zig"),
  "-Mzova_build_options=" + join(root,"bindings/wasm/native/build_options.zig"),
  "-Msqlite_c=" + join(core,"sqlite_c.zig")]);
run([emcc, "-O2", "-I" + zigLib, "-I" + join(root, "include"), "-I" + sqlite,
  "-Wno-incompatible-pointer-types", "-DSQLITE_THREADSAFE=0", "-DSQLITE_ENABLE_FTS5", "-DSQLITE_ENABLE_DBSTAT_VTAB",
  "-DSQLITE_ENABLE_RTREE", "-DSQLITE_ENABLE_GEOPOLY", "-DSQLITE_ENABLE_CARRAY", "-DSQLITE_ENABLE_MATH_FUNCTIONS",
  // Change tracking's preupdate hook (#400), as in native builds.
  "-DSQLITE_ENABLE_PREUPDATE_HOOK",
  // The unmodified sqlite3.c, and Zova's functions that run statements and
  // roll back (src/zova_sqlite.c, decision O2).
  "-DSQLITE_C=zova_sqlite.c", "-DZOVA_STATEMENTS_ONLY", "-I" + join(root, "src"),
  "-DSQLITE_MAX_ATTACHED=30",
  "-DSQLITE_DEFAULT_PAGE_SIZE=4096",
  "-DZOVA_WASM_OPFS",
  "-DZOVA_WASM_FORMAT_VERSION=" + formatVersion,
  join(output, "zova_c.c"), join(wasm, "api/sqlite3-wasm.c"), join(root, spike ? "bindings/wasm/tests/opfs-smoke.c" : "bindings/wasm/native/bridge.c"),
  join(root,"bindings/wasm/native/smoke.c"),
  // Apps building their own module can link plugins statically: C sources,
  // separated by ":", that define zova_wasm_linked_plugins (see README).
  ...(process.env.ZOVA_WASM_PLUGIN_SOURCES ?? "").split(":").filter(Boolean).map(file => resolve(file)),
  "--no-entry", "-sMODULARIZE=1", "-sEXPORT_ES6=1", "-sENVIRONMENT=worker", "-sALLOW_MEMORY_GROWTH=1",
  "-sALLOW_TABLE_GROWTH=1", "-sSTACK_SIZE=1048576", "-sEXPORTED_FUNCTIONS=" + JSON.stringify([...exports,"_zova_wasm_smoke"]),
  "-sEXPORTED_RUNTIME_METHODS=" + JSON.stringify(["HEAPU8","UTF8ToString"]),
  "--post-js", join(output, "post.js"), "-o", join(output, "zova.mjs")]);
