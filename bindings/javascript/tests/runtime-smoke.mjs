import assert from "node:assert/strict";

import {
  abiVersion,
  formatVersion,
  packageVersion,
  sqliteVersion,
} from "../dist/index.js";

assert.equal(packageVersion, "1.6.0");
assert.equal(abiVersion, "1.6.0");
assert.equal(formatVersion, "16");
assert.equal(sqliteVersion, "3.53.4");
