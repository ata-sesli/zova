import assert from "node:assert/strict";

import {
  abiVersion,
  formatVersion,
  packageVersion,
  sqliteVersion,
} from "../dist/index.js";

assert.equal(packageVersion, "2.0.0-alpha.1");
assert.equal(abiVersion, "2.0.0-alpha.1");
assert.equal(formatVersion, "16");
assert.equal(sqliteVersion, "3.53.4");
