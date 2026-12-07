import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";

import { StateStore } from "../bridge/state-store.mjs";
import { SyncEngine } from "../bridge/sync-engine.mjs";

class FakeClient {
  constructor() {
    this.options = { database: "fake" };
    this.docs = new Map();
    this.sequence = 0;
  }

  seed(pathname, content) {
    this.sequence++;
    const data = Buffer.from(content);
    const entry = {
      path: pathname,
      data,
      size: data.byteLength,
      ctime: Date.now(),
      mtime: Date.now(),
      rev: `${this.sequence}-fake`,
      deleted: false,
    };
    this.docs.set(pathname, entry);
    return entry;
  }

  clone(entry) {
    if (!entry) return false;
    return { ...entry, data: Buffer.from(entry.data) };
  }

  async get(pathname) {
    return this.clone(this.docs.get(pathname));
  }

  async put(pathname, bytes, info, safety = {}) {
    if (this.beforePut) {
      const callback = this.beforePut;
      this.beforePut = null;
      await callback();
    }
    const current = this.docs.get(pathname);
    if (safety.expected_rev && current?.rev !== safety.expected_rev) {
      const error = new Error("concurrent remote update");
      error.code = "REMOTE_REVISION_CONFLICT";
      throw error;
    }
    this.sequence++;
    const entry = {
      path: pathname,
      data: Buffer.from(bytes),
      size: bytes.byteLength,
      ctime: info.ctime,
      mtime: info.mtime,
      rev: `${this.sequence}-fake`,
      deleted: false,
    };
    this.docs.set(pathname, entry);
    return this.clone(entry);
  }

  async delete(pathname) {
    this.sequence++;
    this.docs.set(pathname, {
      path: pathname,
      data: Buffer.alloc(0),
      size: 0,
      ctime: Date.now(),
      mtime: Date.now(),
      rev: `${this.sequence}-fake`,
      deleted: true,
    });
    return true;
  }

  async enumerate() {
    return [...this.docs.values()].map((entry) => this.clone(entry));
  }

  async info() {
    return { update_seq: this.sequence };
  }

  startWatch() {}
  async close() {}
}

async function makeFixture(t) {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), "nvim-livesync-engine-"));
  const vault = path.join(root, "vault");
  const stateDir = path.join(root, "state");
  await fs.mkdir(vault, { recursive: true });
  const state = new StateStore(stateDir);
  await state.load();
  const client = new FakeClient();
  const events = [];
  const engine = new SyncEngine({
    vault_path: vault,
    state_dir: stateDir,
    sync: { include: ["**"], exclude: [".obsidian/**"] },
  }, client, state, (event) => events.push(event));
  t.after(async () => {
    if (engine.watcher) await engine.stop();
    await fs.rm(root, { recursive: true, force: true });
  });
  return { root, vault, stateDir, state, client, events, engine };
}

test("initial sync pushes a local-only file", async (t) => {
  const fixture = await makeFixture(t);
  await fs.writeFile(path.join(fixture.vault, "local.md"), "from neovim");

  const summary = await fixture.engine.syncNow();

  assert.equal(summary.pushed, 1);
  assert.equal(fixture.client.docs.get("local.md").data.toString(), "from neovim");
});

test("root dotfiles do not abort startup or enter the local watcher", async (t) => {
  const { vault, client, state, engine } = await makeFixture(t);
  await fs.writeFile(path.join(vault, ".env.obf"), "local hidden data");
  await fs.mkdir(path.join(vault, ".hidden"));
  await fs.writeFile(path.join(vault, ".hidden", "note.md"), "hidden note");
  await fs.writeFile(path.join(vault, "local.md"), "normal note");
  client.seed(".remote.obf", "remote hidden data");
  const put = client.put.bind(client);
  client.put = async (pathname, ...args) => {
    if (pathname.startsWith(".")) throw new Error(`LiveSync rejected put for ${pathname}`);
    return put(pathname, ...args);
  };
  const summary = await engine.start();
  assert.equal(summary.pushed, 1);
  assert.equal(summary.pulled, 0);
  assert.equal(engine.status().phase, "watching");
  assert.equal(await engine.push(".env.obf"), "ignored");
  assert.equal(await engine.pull(".remote.obf"), "ignored");
  engine.scheduleLocal("change", path.join(vault, ".env.obf"));
  assert.equal(engine.debounce.has(".env.obf"), false);
  assert.equal(state.get(".env.obf"), undefined);
  assert.equal(await fs.readFile(path.join(vault, ".env.obf"), "utf8"), "local hidden data");
  assert.equal(client.docs.has(".env.obf"), false);
});

test("excluded paths in existing state are preserved rather than marked deleted", async (t) => {
  const { vault, state, engine } = await makeFixture(t);
  await fs.writeFile(path.join(vault, ".env.obf"), "keep local");
  const known = { local_hash: "previous", remote_rev: "1-existing", deleted: false };
  state.set(".env.obf", { ...known });
  await engine.syncNow();
  assert.deepEqual(state.get(".env.obf"), known);
  assert.equal(await fs.readFile(path.join(vault, ".env.obf"), "utf8"), "keep local");
});

test("initial sync pulls a remote-only file", async (t) => {
  const fixture = await makeFixture(t);
  fixture.client.seed("remote.md", "from obsidian");

  const summary = await fixture.engine.syncNow();

  assert.equal(summary.pulled, 1);
  assert.equal(await fs.readFile(path.join(fixture.vault, "remote.md"), "utf8"), "from obsidian");
});

test("compare reports only differing local and remote paths without syncing", async (t) => {
  const fixture = await makeFixture(t);
  await fs.writeFile(path.join(fixture.vault, "same.md"), "same");
  await fs.writeFile(path.join(fixture.vault, "local.md"), "local");
  await fs.writeFile(path.join(fixture.vault, "different.md"), "local version");
  fixture.client.seed("same.md", "same");
  fixture.client.seed("remote.md", "remote");
  fixture.client.seed("different.md", "remote version");
  fixture.client.seed("unreadable.md", "remote data");
  fixture.client.docs.get("unreadable.md").unavailable = true;

  const differences = await fixture.engine.compare();

  assert.deepEqual(differences.map((entry) => [entry.path, entry.status]), [
    ["different.md", "different"],
    ["local.md", "local_only"],
    ["remote.md", "remote_only"],
    ["unreadable.md", "remote_unreadable"],
  ]);
  assert.deepEqual(fixture.state.state.files, {});
  assert.equal(await fs.readFile(path.join(fixture.vault, "different.md"), "utf8"), "local version");
});

test("diff preview returns UTF-8 text and refuses binary data", async (t) => {
  const fixture = await makeFixture(t);
  await fs.writeFile(path.join(fixture.vault, "note.md"), "local\n");
  fixture.client.seed("note.md", "remote\n");

  const preview = await fixture.engine.diffContent("note.md");
  assert.deepEqual(preview, {
    path: "note.md",
    expected: {
      local_hash: (await fixture.engine.readLocal("note.md")).hash,
      remote_hash: fixture.engine.remoteWithHash(await fixture.client.get("note.md")).hash,
    },
    previewable: true,
    local_text: "local\n",
    remote_text: "remote\n",
  });

  fixture.client.seed("note.md", Buffer.from([0, 1, 2]));
  assert.equal((await fixture.engine.diffContent("note.md")).previewable, false);
  await assert.rejects(fixture.engine.diffContent("../outside.md"), /path is not relative/);
});

test("review refuses changed versions and a vanished source in either direction", async (t) => {
  const { client, engine, vault } = await makeFixture(t);
  const file = path.join(vault, "note.md");
  await fs.writeFile(file, "local");
  client.seed("note.md", "remote");
  const { expected } = await engine.diffContent("note.md");
  const options = { expected, force: true };
  client.seed("note.md", "new remote");
  await assert.rejects(engine.pull("note.md", undefined, options), /versions changed/);
  await fs.unlink(file);
  await assert.rejects(engine.push("note.md", options), /versions changed/);
  assert.equal((await client.get("note.md")).data.toString(), "new remote");
  assert.equal(await engine.pull("note.md", undefined, {
    force: true, expected: (await engine.diffContent("note.md")).expected,
  }), "pulled");
  assert.equal(await fs.readFile(file, "utf8"), "new remote");
});

test("different files without a baseline create a conflict and preserve local data", async (t) => {
  const fixture = await makeFixture(t);
  await fs.writeFile(path.join(fixture.vault, "note.md"), "local value");
  fixture.client.seed("note.md", "remote value");

  const summary = await fixture.engine.syncNow();

  assert.equal(summary.conflicts, 1);
  assert.equal(await fs.readFile(path.join(fixture.vault, "note.md"), "utf8"), "local value");
  const conflict = fixture.events.find((event) => event.event === "conflict");
  assert.ok(conflict);
  assert.equal(await fs.readFile(conflict.local_path, "utf8"), "local value");
  assert.equal(await fs.readFile(conflict.conflict_path, "utf8"), "remote value");
});

test("offline concurrent edits create a conflict", async (t) => {
  const fixture = await makeFixture(t);
  await fs.writeFile(path.join(fixture.vault, "note.md"), "baseline");
  fixture.client.seed("note.md", "baseline");
  await fixture.engine.syncNow();

  await fs.writeFile(path.join(fixture.vault, "note.md"), "local edit");
  fixture.client.seed("note.md", "remote edit");
  const summary = await fixture.engine.syncNow();

  assert.equal(summary.conflicts, 1);
  assert.equal(await fs.readFile(path.join(fixture.vault, "note.md"), "utf8"), "local edit");
});

test("a dirty Neovim buffer prevents a remote overwrite", async (t) => {
  const fixture = await makeFixture(t);
  await fs.writeFile(path.join(fixture.vault, "note.md"), "baseline");
  fixture.client.seed("note.md", "baseline");
  await fixture.engine.syncNow();

  fixture.engine.setBufferState("note.md", true);
  fixture.client.seed("note.md", "remote edit");
  const summary = await fixture.engine.syncNow();

  assert.equal(summary.conflicts, 1);
  assert.equal(await fs.readFile(path.join(fixture.vault, "note.md"), "utf8"), "baseline");
  assert.match(
    fixture.events.find((event) => event.event === "conflict").reason,
    /unsaved changes/,
  );
});

test("a remote deletion removes an unchanged local file", async (t) => {
  const fixture = await makeFixture(t);
  await fs.writeFile(path.join(fixture.vault, "note.md"), "baseline");
  fixture.client.seed("note.md", "baseline");
  await fixture.engine.syncNow();

  await fixture.client.delete("note.md");
  const summary = await fixture.engine.syncNow();

  assert.equal(summary.pulled, 1);
  await assert.rejects(fs.stat(path.join(fixture.vault, "note.md")), { code: "ENOENT" });
  const applied = fixture.events.find((event) => event.event === "applied" && event.action === "trash");
  assert.ok(applied);
  assert.equal(await fs.readFile(applied.trash_path, "utf8"), "baseline");
});

test("a local deletion creates a remote tombstone", async (t) => {
  const fixture = await makeFixture(t);
  const localPath = path.join(fixture.vault, "note.md");
  await fs.writeFile(localPath, "baseline");
  fixture.client.seed("note.md", "baseline");
  await fixture.engine.syncNow();

  await fs.unlink(localPath);
  const summary = await fixture.engine.syncNow();

  assert.equal(summary.pushed, 1);
  assert.equal(fixture.client.docs.get("note.md").deleted, true);
});

test("force push explicitly resolves a conflict in favour of local data", async (t) => {
  const fixture = await makeFixture(t);
  await fs.writeFile(path.join(fixture.vault, "note.md"), "local value");
  fixture.client.seed("note.md", "remote value");
  assert.equal((await fixture.engine.syncNow()).conflicts, 1);

  const outcome = await fixture.engine.push("note.md", { force: true });

  assert.equal(outcome, "pushed");
  assert.equal(fixture.client.docs.get("note.md").data.toString(), "local value");
  assert.equal((await fixture.engine.syncNow()).conflicts, 0);
});

test("force pull explicitly resolves a conflict in favour of remote data", async (t) => {
  const fixture = await makeFixture(t);
  const localPath = path.join(fixture.vault, "note.md");
  await fs.writeFile(localPath, "local value");
  fixture.client.seed("note.md", "remote value");
  assert.equal((await fixture.engine.syncNow()).conflicts, 1);

  const outcome = await fixture.engine.pull("note.md", undefined, { force: true });

  assert.equal(outcome, "pulled");
  assert.equal(await fs.readFile(localPath, "utf8"), "remote value");
  assert.equal((await fixture.engine.syncNow()).conflicts, 0);
});

test("force pull still protects an unsaved buffer", async (t) => {
  const fixture = await makeFixture(t);
  const localPath = path.join(fixture.vault, "note.md");
  await fs.writeFile(localPath, "local value");
  fixture.client.seed("note.md", "remote value");
  fixture.engine.setBufferState("note.md", true);

  const outcome = await fixture.engine.pull("note.md", undefined, { force: true });

  assert.equal(outcome, "conflict");
  assert.equal(await fs.readFile(localPath, "utf8"), "local value");
});

test("files reached through a symlinked directory are rejected", async (t) => {
  const fixture = await makeFixture(t);
  const outside = path.join(fixture.root, "outside");
  await fs.mkdir(outside);
  await fs.writeFile(path.join(outside, "secret.md"), "outside vault");
  try {
    await fs.symlink(
      outside,
      path.join(fixture.vault, "linked"),
      process.platform === "win32" ? "junction" : "dir",
    );
  } catch (error) {
    if (error?.code === "EPERM" || error?.code === "EACCES") {
      t.skip("creating a symlink is not permitted on this host");
      return;
    }
    throw error;
  }

  await assert.rejects(
    fixture.engine.readLocal("linked/secret.md"),
    /symbolic links are not synchronised/,
  );
});

test("a remote revision change during put becomes a conflict", async (t) => {
  const fixture = await makeFixture(t);
  const localPath = path.join(fixture.vault, "note.md");
  await fs.writeFile(localPath, "baseline");
  fixture.client.seed("note.md", "baseline");
  await fixture.engine.syncNow();

  await fs.writeFile(localPath, "local edit");
  fixture.client.beforePut = async () => {
    fixture.client.seed("note.md", "last-second remote edit");
  };
  const outcome = await fixture.engine.push("note.md");

  assert.equal(outcome, "conflict");
  assert.equal(fixture.client.docs.get("note.md").data.toString(), "last-second remote edit");
  assert.equal(await fs.readFile(localPath, "utf8"), "local edit");
});

test("force push refuses to publish a stale file behind an unsaved buffer", async (t) => {
  const fixture = await makeFixture(t);
  const localPath = path.join(fixture.vault, "note.md");
  await fs.writeFile(localPath, "disk value");
  fixture.client.seed("note.md", "remote value");
  fixture.engine.setBufferState("note.md", true);

  const outcome = await fixture.engine.push("note.md", { force: true });

  assert.equal(outcome, "conflict");
  assert.equal(fixture.client.docs.get("note.md").data.toString(), "remote value");
});

test("an unreadable remote file preserves its local file and baseline while others sync", async (t) => {
  const fixture = await makeFixture(t);
  const localPath = path.join(fixture.vault, "note.md");
  await fs.writeFile(localPath, "baseline");
  fixture.client.seed("note.md", "baseline");
  await fixture.engine.syncNow();
  const baseline = structuredClone(fixture.state.get("note.md"));
  const remote = fixture.client.docs.get("note.md");
  remote.unavailable = true;
  remote.read_error = "missing chunk";
  fixture.client.seed("healthy.md", "new remote note");

  const summary = await fixture.engine.syncNow();
  assert.equal(summary.skipped, 1);
  assert.equal(summary.pulled, 1);
  assert.equal(await fs.readFile(localPath, "utf8"), "baseline");
  assert.deepEqual(fixture.state.get("note.md"), baseline);
  assert.equal(fixture.engine.status().unreadable, 1);
  assert.equal(fixture.events.filter((event) => event.event === "warning").length, 1);

  // An explicit retry can recover after the missing chunks become available.
  delete remote.unavailable;
  delete remote.read_error;
  await fixture.engine.syncNow();
  assert.equal(fixture.engine.status().unreadable, 0);
});

test("unreadable live documents cannot be overwritten or deleted even by forced commands", async (t) => {
  const fixture = await makeFixture(t);
  const localPath = path.join(fixture.vault, "note.md");
  await fs.writeFile(localPath, "local note");
  const remote = fixture.client.seed("note.md", "remote note");
  remote.unavailable = true;
  remote.read_error = "missing chunk";

  for (const force of [false, true]) {
    assert.equal(await fixture.engine.push("note.md", { force }), "skipped");
    assert.equal(await fixture.engine.pull("note.md", undefined, { force }), "skipped");
  }
  assert.equal(await fs.readFile(localPath, "utf8"), "local note");
  await fs.unlink(localPath);
  assert.equal(await fixture.engine.push("note.md"), "skipped");
  assert.equal(fixture.client.docs.get("note.md"), remote);
  assert.equal(fixture.state.get("note.md"), undefined);
});

test("initial sync ignores a historical deletion without trying to restore an empty file", async (t) => {
  const fixture = await makeFixture(t);
  await fixture.client.delete("historical.md");
  fixture.client.seed("healthy.md", "healthy content");
  const summary = await fixture.engine.syncNow();
  assert.equal(summary.pulled, 1);
  assert.equal(summary.skipped, 0);
  await assert.rejects(fs.stat(path.join(fixture.vault, "historical.md")), { code: "ENOENT" });
  assert.equal(await fs.readFile(path.join(fixture.vault, "healthy.md"), "utf8"), "healthy content");
});
