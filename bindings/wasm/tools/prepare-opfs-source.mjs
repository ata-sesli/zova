import { existsSync, mkdirSync } from "node:fs";
import { resolve, join } from "node:path";
import { createHash } from "node:crypto";
const output = resolve(process.argv[2]);
mkdirSync(output,{recursive:true});
const archive = join(output,"sqlite-src-3550000.zip");
const digest = "1f452f4ec87773effe57e6cb21a437383b90837d4ad68873de3cecca3c193f0f";
const matches = (bytes) => createHash("sha3-256").update(bytes).digest("hex") === digest;
if (!existsSync(archive)) {
  const response = await fetch("https://sqlite.org/2026/sqlite-src-3550000.zip");
  if (!response.ok) throw new Error(`SQLite source download failed: ${response.status}`);
  const bytes = new Uint8Array(await response.arrayBuffer());
  if (!matches(bytes)) throw new Error("SQLite archive checksum mismatch");
  await Bun.write(archive,bytes);
}
if (!matches(new Uint8Array(await Bun.file(archive).arrayBuffer()))) throw new Error("SQLite archive checksum mismatch");
const source = join(output,"sqlite-src-3550000");
if (!existsSync(source)) {
  const result = Bun.spawnSync(["unzip","-q",archive,"-d",output],{stdout:"inherit",stderr:"inherit"});
  if(result.exitCode) throw new Error("SQLite extraction failed");
}
console.log(source);
