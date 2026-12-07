import assert from "node:assert/strict";
import test from "node:test";

import { CouchClient } from "../bridge/couch-client.mjs";
import { SafeFileManipulator } from "../bridge/file-manipulator.mjs";

function makeClient(beginWatch) {
  const client = new CouchClient({
    url: "https://example.invalid",
    database: "test",
    username: "test",
    password: "test",
  }, { fetch: globalThis.fetch, close: async () => {} });
  client.manipulator = { since: "", beginWatch };
  return client;
}

test("accepts DirectFileManipulator's undefined success value from beginWatch", () => {
  let rawFilter;
  const client = makeClient((_callback, filter) => {
    rawFilter = filter;
    return undefined;
  });
  assert.doesNotThrow(() => client.startWatch("42", async () => {}, () => true));
  assert.equal(client.manipulator.since, "42");
  assert.equal(rawFilter, undefined, "encrypted raw metadata must not be path-filtered");
});

test("rejects DirectFileManipulator's explicit false duplicate-watch value", () => {
  const client = makeClient(() => false);
  assert.throws(
    () => client.startWatch("now", async () => {}, () => true),
    /already running/,
  );
});

test("applies path filtering only after an entry has been decoded", async () => {
  let rawCallback;
  const client = makeClient((callback) => {
    rawCallback = callback;
    return undefined;
  });
  client.decodeEntry = (entry) => entry;
  const received = [];
  client.startWatch("now", async (entry) => received.push(entry.path), (entry) => {
    return entry.path.startsWith("allowed/");
  });

  await rawCallback({ path: "encrypted-raw-value" }, 1);
  await rawCallback({ path: "allowed/note.md" }, 2);
  assert.deepEqual(received, ["allowed/note.md"]);
});

function metadataFixture(read) {
  const manipulator = Object.create(SafeFileManipulator.prototype);
  manipulator.liveSyncLocalDB = { getDBEntryFromMeta: read };
  return manipulator;
}

test("deleted metadata never loads garbage-collected chunks", async () => {
  const manipulator = metadataFixture(async () => {
    assert.fail("deleted notes must not load their former chunks");
  });
  const client = makeClient();
  for (const flag of ["deleted", "_deleted"]) {
    const entry = await manipulator.getByMeta({
      path: "deleted.md", type: "plain", children: ["h:missing"], [flag]: true,
    });
    const decoded = client.decodeEntry(entry);
    assert.equal(decoded.deleted, true);
    assert.equal(decoded.data.length, 0);
    assert.equal(decoded.unavailable, undefined);
  }
});

test("unreadable live metadata is distinct from deletion and an empty note", async () => {
  const manipulator = metadataFixture(async () => false);
  const client = makeClient();
  const entry = client.decodeEntry(await manipulator.getByMeta({
    path: "broken.md", type: "plain", _rev: "2-existing", children: ["h:missing"],
  }));
  assert.equal(entry.deleted, false);
  assert.equal(entry.unavailable, true);
  assert.equal(entry.rev, "2-existing");
  assert.match(entry.read_error, /Corrupted document/);
});

test("metadata enumeration continues past tombstones and unreadable live files", async () => {
  const client = makeClient();
  client.manipulator = metadataFixture(async (meta) => {
    if (meta.path === "broken.md") throw new Error("missing chunk");
    if (meta.deleted) assert.fail("tombstone contents must not be loaded");
    return { ...meta, data: ["healthy"] };
  });
  client.manipulator.enumerateAllNormalDocs = async function* (options) {
    assert.equal(options.metaOnly, true);
    yield { path: "deleted.md", type: "plain", deleted: true };
    yield { path: "broken.md", type: "plain" };
    yield { path: "healthy.md", type: "plain" };
  };
  const entries = await client.enumerate();
  assert.equal(entries.length, 3);
  assert.equal(entries[0].deleted, true);
  assert.equal(entries[1].unavailable, true);
  assert.equal(entries[2].data.toString(), "healthy");
});

test("get distinguishes a missing record, a tombstone, and an unreadable live file", async () => {
  const client = makeClient();
  client.manipulator = metadataFixture(async () => false);
  client.manipulator.path2id = async (pathname) => pathname;
  client.manipulator.rawGet = async (pathname) => {
    if (pathname === "missing.md") return false;
    return { path: pathname, type: "plain", deleted: pathname === "deleted.md" };
  };
  assert.equal(await client.get("missing.md"), false);
  assert.equal((await client.get("deleted.md")).deleted, true);
  assert.equal((await client.get("broken.md")).unavailable, true);
});

test("the official watch callback can deliver deletions with missing chunks", async () => {
  let rawCallback;
  const client = makeClient((callback) => { rawCallback = callback; });
  const manipulator = metadataFixture(async () => {
    assert.fail("watch must not read a deleted note's chunks");
  });
  const received = [];
  client.startWatch("now", async (entry) => received.push(entry));
  await rawCallback(await manipulator.getByMeta({
    path: "deleted.md", type: "plain", deleted: true, children: ["h:gone"],
  }), 1);
  assert.equal(received[0].deleted, true);
  assert.equal(received[0].data.length, 0);
});
