import { chromium, firefox } from "playwright";
import { resolve, join } from "node:path";
import { stat } from "node:fs/promises";
import { testOwnership } from "./ownership-browser.mjs";
import { testDurability } from "./durability-browser.mjs";
import { testMigration } from "./migration-browser.mjs";
import { testObjectStreaming } from "./object-stream-browser.mjs";
import { testMaintenance } from "./maintenance-browser.mjs";
import { testTransfer } from "./transfer-browser.mjs";
import { copyFile, mkdtemp } from "node:fs/promises";
import { tmpdir } from "node:os";
import { Database as SQLite } from "bun:sqlite";

// ZOVA_WASM_BROWSER selects the engine: chromium (default) or firefox.
const engine = process.env.ZOVA_WASM_BROWSER ?? "chromium";
if (engine !== "chromium" && engine !== "firefox") throw new Error("ZOVA_WASM_BROWSER must be chromium or firefox");
const [installedPackage, argumentHelium] = process.argv.slice(2);
// Helium is a Chromium build; Firefox runs Playwright's bundled Firefox.
const helium = engine === "chromium" ? argumentHelium ?? process.env.HELIUM_EXECUTABLE : undefined;
if (!installedPackage) throw new Error("usage: bun playwright-browser.mjs <installed-zova-wasm-directory> [helium-executable]");
if (engine === "chromium" && !helium && process.env.CI !== "true") throw new Error("Local tests require HELIUM_EXECUTABLE pointing to installed Helium");
if (helium && !(await stat(helium)).isFile()) throw new Error("HELIUM_EXECUTABLE must name an installed Helium executable");
// Migration is checked against the native CLI's result for the same fixtures,
// and against a database written by the published previous-format package.
const nativeCli = process.env.ZOVA_NATIVE_CLI;
const previousPackage = process.env.ZOVA_WASM_PREVIOUS_PACKAGE;
if (!nativeCli || !previousPackage) throw new Error("Set ZOVA_NATIVE_CLI and ZOVA_WASM_PREVIOUS_PACKAGE (see tools/check-browser-package.sh)");
const fixtures = new URL("../../../tests/fixtures/", import.meta.url).pathname;
const migrationFormats = [9, 10, 11, 12, 13, 14, 15];
const nativeMigrated = await mkdtemp(join(process.env.TMPDIR ?? tmpdir(), "zova-native-migrated-"));
for (const format of migrationFormats) {
  // Native migration writes CWAL; the browser's import makes the copy a
  // browser database (#687).
  const destination = join(nativeMigrated, `format-${format}.zova`);
  const migrated = Bun.spawnSync([nativeCli, "migrate", join(fixtures, `format-${format}.zova`), destination], { stderr: "inherit" });
  if (migrated.exitCode !== 0) throw new Error(`Native migration of format ${format} failed`);
}
// Not a finished copy: it names a replication history.
{
  await copyFile(join(nativeMigrated, "format-15.zova"), join(nativeMigrated, "history-format-15.zova"));
  const history = new SQLite(join(nativeMigrated, "history-format-15.zova"));
  history.exec("insert into _zova_meta(key, value) values ('history_id', '00112233445566778899aabbccddeeff')");
  history.close();
}
// An ordinary SQLite database for Database.convertSqliteToPersistent.
const plainSqlite = join(nativeMigrated, "plain.sqlite");
{
  const plain = new SQLite(plainSqlite);
  plain.exec("create table notes(id integer primary key, body text not null); insert into notes(body) values ('from sqlite')");
  plain.close();
}
let resolveReport;
const report = new Promise(resolve => { resolveReport = resolve; });
const server = Bun.serve({
  hostname: "127.0.0.1", port: 0,
  async fetch(request) {
    const path = new URL(request.url).pathname;
    if (path === "/result" && request.method === "POST") {
      resolveReport(await request.json()); return new Response("ok");
    }
    if (path === "/") return new Response('<script type="module" src="/test.mjs"></script>', { headers: { "Content-Type": "text/html" } });
    if (path === "/extension-fixture.json" || path === "/extension-missing.zova") return new Response(Bun.file(new URL("." + path, import.meta.url)));
    if (path === "/plain.sqlite") return new Response(Bun.file(plainSqlite));
    if (path === "/sql-function-fixture.mjs") return new Response(Bun.file(new URL("./sql-function-fixture.mjs", import.meta.url)), { headers: { "Content-Type": "text/javascript" } });
    if (path === "/vector-fixture.json") return new Response(Bun.file(new URL("./vector-fixture.json", import.meta.url)));
    if (path === "/graph-fixture.json") return new Response(Bun.file(new URL("./graph-fixture.json", import.meta.url)));
    if (path === "/fixture-codec.mjs") return new Response(Bun.file(new URL("./fixture-codec.mjs", import.meta.url)), { headers: { "Content-Type": "text/javascript" } });
    if (path === "/object-fixture.json") return new Response(Bun.file(new URL("./object-fixture.json", import.meta.url)));
    if (path === "/helpers.mjs") return new Response(Bun.file(new URL("./browser-helpers.mjs", import.meta.url)), { headers: { "Content-Type": "text/javascript" } });
    if (path === "/previous") return new Response('<script type="module">import * as zova from "/previous/dist/index.js"; globalThis.previous = zova;</script>', { headers: { "Content-Type": "text/html" } });
    if (/^\/previous\/(?:dist\/[a-z-]+\.(?:js|mjs)|zova\.(?:mjs|wasm))$/.test(path)) return new Response(Bun.file(join(resolve(previousPackage), path.slice(10))));
    if (/^\/fixtures\/(?:bound-main-)?format-\d+\.zova$/.test(path)) return new Response(Bun.file(join(fixtures, path.slice(10))));
    if (/^\/native\/(?:history-)?format-\d+\.zova$/.test(path)) return new Response(Bun.file(join(nativeMigrated, path.slice(8))));
    if (path === "/seed.mjs") return new Response(`
      import init from '/package/zova.mjs';
      onmessage = async ({data}) => {
        let pool;
        try {
          const sqlite = await (await init()).zovaOpfsBootstrap();
          pool = await sqlite.installOpfsSAHPoolVfs({directory:'.zova-' + data.name,initialCapacity:6});
          pool.importDb('/db.zova', data.bytes);
          pool.pauseVfs();
          postMessage({});
        } catch(error) { pool?.pauseVfs(); postMessage({error:String(error)}); }
      };`, {headers:{"Content-Type":"text/javascript"}});
    if (path === "/failure") return new Response('<script type="module">import * as zova from "/package/dist/index.js"; globalThis.zova = zova;</script>', { headers: { "Content-Type": "text/html" } });
    if (path === "/test.mjs") return new Response(Bun.file(new URL("./package-browser.mjs", import.meta.url)));
    if (path === "/readme-example.mjs") {
      const readme = await Bun.file(new URL("../README.md", import.meta.url)).text();
      const example = readme.match(/<!-- persistent-example -->\s*```js\n([\s\S]*?)```/);
      if (!example) throw new Error('Persistent README example missing');
      return new Response(example[1].replace("'zova-wasm'", "'/package/dist/index.js'"), {headers:{'Content-Type':'text/javascript'}});
    }
    if (path === "/snapshot.mjs") return new Response(`
      import init from '/package/zova.mjs';
      onmessage = async ({data}) => {
        let pool;
        try {
          const module = await init();
          const sqlite = await module.zovaOpfsBootstrap();
          pool = await sqlite.installOpfsSAHPoolVfs({directory:'.zova-' + data,initialCapacity:6});
          const bytes = pool.exportFile('/db.zova');
          const hash = Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256', bytes)));
          pool.pauseVfs();
          postMessage({hash});
        } catch(error) { pool?.pauseVfs(); postMessage({error:String(error)}); }
      };`, {headers:{"Content-Type":"text/javascript"}});
    if (/^\/package\/(?:dist\/[a-z-]+\.(?:js|mjs)|zova\.(?:mjs|wasm))$/.test(path)) {
      return new Response(Bun.file(join(resolve(installedPackage), path.slice(9))));
    }
    return new Response("Not found", { status: 404 });
  },
});
let browser;
let deadline;
try {
  // Local Chromium runs use Helium; CI uses Playwright's bundled browsers.
  browser = engine === "firefox" ? await firefox.launch({ headless: true })
    : await chromium.launch({ ...(helium ? { executablePath: resolve(helium) } : {}), headless: true });
  const context = await browser.newContext();
  const page = await context.newPage();
  page.on("pageerror", error => resolveReport({ ok: false, error: error.message }));
  // The page test takes about 25 s in Chromium and 50 s in Firefox.
  deadline = setTimeout(() => resolveReport({ ok: false, error: "Browser test timed out" }), 120000);
  const base = `http://127.0.0.1:${server.port}`;
  await page.goto(base);
  const result = await report;
  if (!result.ok) throw new Error(JSON.stringify(result));
  clearTimeout(deadline);

  // Exercise native carray pointer binding as well as the SQL-only modules
  // inside the actual packaged WebAssembly instance.
  const capabilities = await page.evaluate(async () => {
    const {default: init} = await import('/package/zova.mjs');
    const module = await init();
    return Number(module._zova_wasm_smoke());
  });
  if (capabilities !== 0) throw new Error(`SQLite WASM capability probe: ${capabilities}`);

  // Test actual worker initialization failure from the installed artifact.
  const failedPage = await context.newPage();
  await failedPage.route("**/dist/worker.mjs", route => route.abort());
  await failedPage.goto(`${base}/failure`);
  await failedPage.waitForFunction(() => Boolean(globalThis.zova));
  const initializationFailed = await failedPage.evaluate(async () => {
    try { await globalThis.zova.Database.createMemory(); return false; }
    catch (error) { return error instanceof globalThis.zova.ZovaError; }
  });
  if (!initializationFailed) throw new Error("Worker initialization failure was not typed");

  const failurePage = await context.newPage();
  await failurePage.goto(`${base}/failure`);
  await failurePage.waitForFunction(() => Boolean(globalThis.zova));
  const workerReady = failurePage.waitForEvent("worker");
  await failurePage.evaluate(async () => { globalThis.db = await globalThis.zova.Database.createMemory(); });
  const worker = await workerReady;
  await worker.evaluate(() => { setTimeout(() => { throw new Error("intentional worker fault"); }, 0); });
  await failurePage.waitForFunction(() => globalThis.db.closed);
  const runtimeFailed = await failurePage.evaluate(async () => {
    try { await globalThis.db.query("SELECT 1"); return false; }
    catch (error) { return error instanceof globalThis.zova.ZovaError; }
  });
  if (!runtimeFailed) throw new Error("Worker runtime failure was not typed");
  const persistencePage = await context.newPage();
  await persistencePage.goto(`${base}/failure`);
  await persistencePage.waitForFunction(() => Boolean(globalThis.zova));
  await persistencePage.evaluate(async () => {
    const snapshot = name => new Promise((resolve, reject) => {
      const worker = new Worker('/snapshot.mjs', {type:'module'});
      worker.onmessage = ({data}) => { worker.terminate(); data.error ? reject(new Error(data.error)) : resolve(JSON.stringify(data.hash)); };
      worker.onerror = event => { worker.terminate(); reject(new Error(event.message)); };
      worker.postMessage(name);
    });
    for (const sql of ["UPDATE _zova_meta SET value='10' WHERE key='format_version'", "UPDATE _zova_meta SET value='11' WHERE key='format_version'", "UPDATE _zova_meta SET value='999' WHERE key='format_version'", "DROP TABLE _zova_meta"]) {
      const name = 'reject-' + crypto.randomUUID();
      const db = await globalThis.zova.Database.openPersistent(name);
      await db.exec(sql);
      await db.close();
      const before = await snapshot(name);
      for (let attempt = 0; attempt < 2; attempt++) {
        let rejected = false;
        try { const unexpected = await globalThis.zova.Database.openPersistent(name); await unexpected.close(); }
        catch(error) { rejected = error instanceof globalThis.zova.ZovaError; }
        if (!rejected) throw new Error('Invalid format/schema accepted');
        if (before !== await snapshot(name)) throw new Error('Failed open changed stored database');
      }
    }
  });
  const unavailablePage = await context.newPage();
  await unavailablePage.route('**/dist/worker.mjs', async route => {
    const response = await route.fetch();
    await route.fulfill({response, body:'Object.defineProperty(navigator, "storage", {value:undefined});\n' + await response.text()});
  });
  await unavailablePage.goto(`${base}/failure`);
  await unavailablePage.waitForFunction(() => Boolean(globalThis.zova));
  const unavailable = await unavailablePage.evaluate(async () => {
    try { await globalThis.zova.Database.openPersistent('unavailable'); return false; }
    catch(error) { return error instanceof globalThis.zova.ZovaError && error.code === 'ZOVA_CANT_OPEN'; }
  });
  if (!unavailable) throw new Error('Missing OPFS did not reject without fallback');
  const preservedName = 'preserve-' + Date.now();
  await persistencePage.evaluate(async name => {
    const db = await globalThis.zova.Database.openPersistent(name);
    await db.exec('CREATE TABLE kept(value); INSERT INTO kept VALUES(17)');
    await db.close();
  }, preservedName);
  const acquisitionPage = await context.newPage();
  await acquisitionPage.route('**/dist/worker.mjs', async route => {
    const response = await route.fetch();
    await route.fulfill({response, body:'FileSystemFileHandle.prototype.createSyncAccessHandle = async () => { throw new Error("injected acquisition failure"); };\n' + await response.text()});
  });
  await acquisitionPage.goto(`${base}/failure`);
  await acquisitionPage.waitForFunction(() => Boolean(globalThis.zova));
  const acquisitionFailed = await acquisitionPage.evaluate(async name => {
    try { await globalThis.zova.Database.openPersistent(name); return false; }
    catch { return true; }
  }, preservedName);
  if (!acquisitionFailed) throw new Error('Injected acquisition unexpectedly succeeded');
  await persistencePage.evaluate(async name => {
    const db = await globalThis.zova.Database.openPersistent(name);
    try {
      if ((await db.query('SELECT value FROM kept')).rows[0][0] !== 17n) throw new Error('Pool initialization failure lost data');
    } finally { await db.close(); }
  }, preservedName);
  const wasmBytes = (await stat(join(installedPackage, "zova.wasm"))).size;
  await testDurability(context, base);
  await testMigration(context, base, migrationFormats);
  await testMaintenance(context, base);
  const transfer = await testTransfer(context, base, Number(process.env.ZOVA_WASM_TRANSFER_MIB ?? 128));
  // A new context starts with empty storage. Chromium gives a site in an
  // incognito context a quota of 5-6.7% of physical memory, drawn at random,
  // and the databases earlier tests leave in `context` plus this stream could
  // exceed it (#281).
  const streamContext = await browser.newContext();
  const objectStreaming = await testObjectStreaming(streamContext, base, Number(process.env.ZOVA_WASM_STREAM_MIB ?? 512))
    .finally(() => streamContext.close());
  const examplePage = await context.newPage();
  await examplePage.goto(`${base}/failure`);
  const printed = [];
  examplePage.on('console', message => printed.push(message.text()));
  await examplePage.evaluate(() => import('/readme-example.mjs'));
  if (!printed.includes('Keep this task') || !printed.includes('sage')) throw new Error('README example results differ');
  await testOwnership(browser, base);
  console.log(JSON.stringify({ ...result, browser: `${engine} ${browser.version()}`, initializationFailure: true, runtimeFailure: true,
    persistentReopen: true, rejectedOpenPreservesBytes: true, missingOpfs: true,
    poolInitializationFailurePreservesData: true, exclusiveOwnership: true,
    durabilityAndInjectedStorageFaults: true, migration: true, maintenance: true, transfer, objectStreaming, wasmBytes }));
} finally {
  clearTimeout(deadline);
  await browser?.close();
  server.stop(true);
}
