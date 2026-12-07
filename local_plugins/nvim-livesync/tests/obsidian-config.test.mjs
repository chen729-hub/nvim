import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import { SALT_OF_PASSPHRASE } from "@vrtmrz/livesync-commonlib/compat/common/types";
import { encryptString } from "@vrtmrz/livesync-commonlib/compat/encryption/stringEncryption";

import { loadObsidianConnection } from "../bridge/obsidian-config.mjs";

test("imports an encrypted Obsidian LiveSync configuration", async (t) => {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), "nvim-livesync-config-"));
  t.after(async () => await fs.rm(root, { recursive: true, force: true }));

  const key = `*${SALT_OF_PASSPHRASE}`;
  const encryptedCouchDBConnection = await encryptString(JSON.stringify({
    couchDB_URI: "https://couch.example.test/",
    couchDB_DBNAME: "obsidian",
    couchDB_USER: "alice",
    couchDB_PASSWORD: "correct horse battery staple",
  }), key);
  const encryptedPassphrase = await encryptString("vault-key", key);
  const dataPath = path.join(root, "data.json");
  await fs.writeFile(dataPath, JSON.stringify({
    configPassphraseStore: "",
    encryptedCouchDBConnection,
    encryptedPassphrase,
    encrypt: true,
    usePathObfuscation: true,
    encryptInternalMetadata: true,
    idDerivationVersion: 0,
    customChunkSize: 60,
    minimumChunkSize: 20,
    hashAlg: "xxhash64",
    chunkSplitterVersion: "v3-rabin-karp",
    E2EEAlgorithm: "v2",
  }));

  const result = await loadObsidianConnection({
    data_path: dataPath,
    database_override: "isolated-test",
  });

  assert.equal(result.url, "https://couch.example.test");
  assert.equal(result.database, "isolated-test");
  assert.equal(result.username, "alice");
  assert.equal(result.password, "correct horse battery staple");
  assert.equal(result.passphrase, "vault-key");
  assert.equal(result.obfuscatePassphrase, "vault-key");
  assert.equal(result.encryptInternalMetadata, true);
  assert.equal(result.chunkSplitterVersion, "v3-rabin-karp");
  assert.equal(result.E2EEAlgorithm, "v2");
});
