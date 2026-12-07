import crypto from "node:crypto";
import fs from "node:fs/promises";
import path from "node:path";

import chokidar from "chokidar";

import { createPathPolicy, normaliseRelativePath } from "./path-policy.mjs";

function sha256(bytes) {
  return crypto.createHash("sha256").update(bytes).digest("hex");
}

function sameRevision(known, remote) {
  return Boolean(known?.remote_rev && remote?.rev && known.remote_rev === remote.rev);
}

function snapshot(local, remote) {
  return { local_hash: local?.hash ?? null, remote_hash: remote?.hash ?? null };
}

function checkSnapshot(expected, local, remote, source) {
  if (!expected) return;
  const actual = snapshot(local, remote);
  if (!source || source.deleted || expected.local_hash !== actual.local_hash
    || expected.remote_hash !== actual.remote_hash) {
    throw new Error("versions changed; refresh the comparison");
  }
}

export class SyncEngine {
  constructor(config, client, stateStore, emit) {
    this.config = config;
    this.client = client;
    this.stateStore = stateStore;
    this.emit = emit;
    this.vault = path.resolve(config.vault_path);
    this.policy = createPathPolicy(config.sync);
    this.watcher = null;
    this.stopped = false;
    this.pathQueues = new Map();
    this.debounce = new Map();
    this.suppressed = new Map();
    this.dirtyBuffers = new Set();
    this.unavailable = new Map();
    this.artifactSequence = 0;
    this.stats = { pushed: 0, pulled: 0, conflicts: 0 };
  }

  artifactStamp() {
    this.artifactSequence++;
    return `${new Date().toISOString().replaceAll(":", "-").replaceAll(".", "-")}-${this.artifactSequence}`;
  }

  status() {
    return {
      phase: this.stopped ? "stopped" : (this.watcher ? "watching" : "starting"),
      database: this.client.options.database,
      ...this.stats,
      unreadable: this.unavailable.size,
      unreadable_paths: [...this.unavailable.keys()],
      conflicts_dir: path.join(this.config.state_dir, "conflicts"),
    };
  }

  absolute(relative) {
    const normal = normaliseRelativePath(relative);
    const full = path.resolve(this.vault, ...normal.split("/"));
    const prefix = this.vault.endsWith(path.sep) ? this.vault : `${this.vault}${path.sep}`;
    const left = process.platform === "win32" ? full.toLowerCase() : full;
    const right = process.platform === "win32" ? prefix.toLowerCase() : prefix;
    if (!left.startsWith(right)) throw new Error(`path escapes vault: ${relative}`);
    return { normal, full };
  }

  relative(full) {
    return normaliseRelativePath(path.relative(this.vault, full).replaceAll("\\", "/"));
  }

  async assertNoSymlinkComponents(relative) {
    const resolved = this.absolute(relative);
    let cursor = this.vault;
    for (const segment of resolved.normal.split("/")) {
      cursor = path.join(cursor, segment);
      try {
        const stat = await fs.lstat(cursor);
        if (stat.isSymbolicLink()) {
          throw new Error(`symbolic links are not synchronised: ${relative}`);
        }
      } catch (error) {
        if (error?.code === "ENOENT") break;
        throw error;
      }
    }
    return resolved;
  }

  isRemotePathAllowed(relative) {
    return this.policy.accepts(relative);
  }

  enqueue(relative, operation) {
    const key = normaliseRelativePath(relative);
    const previous = this.pathQueues.get(key) || Promise.resolve();
    const next = previous.catch(() => {}).then(operation);
    this.pathQueues.set(key, next);
    return next.finally(() => {
      if (this.pathQueues.get(key) === next) this.pathQueues.delete(key);
    });
  }

  async readLocal(relative) {
    const { full } = await this.assertNoSymlinkComponents(relative);
    try {
      const stat = await fs.lstat(full);
      if (!stat.isFile() || stat.isSymbolicLink()) return false;
      const data = await fs.readFile(full);
      return {
        path: relative,
        full,
        data,
        hash: sha256(data),
        ctime: stat.birthtimeMs || stat.ctimeMs,
        mtime: stat.mtimeMs,
        size: stat.size,
      };
    } catch (error) {
      if (error?.code === "ENOENT") return false;
      throw error;
    }
  }

  remoteWithHash(remote) {
    if (!remote || remote.deleted || remote.unavailable) return remote;
    return { ...remote, hash: sha256(remote.data) };
  }

  skipUnavailable(relative, remote) {
    const message = remote.read_error || "could not read remote document";
    if (this.unavailable.get(relative) !== message) {
      this.emit({ event: "warning", path: relative,
        message: `skipped unreadable remote document: ${relative}; local file preserved (${message})` });
    }
    this.unavailable.set(relative, message);
    return "skipped";
  }

  record(relative, local, remote, deleted = false) {
    this.stateStore.set(relative, {
      local_hash: local?.hash ?? null,
      local_mtime: local?.mtime ?? null,
      remote_hash: remote?.hash ?? null,
      remote_rev: remote?.rev ?? null,
      deleted,
      synced_at: Date.now(),
    });
  }

  async writeRemote(relative, remote) {
    if (this.dirtyBuffers.has(relative)) {
      return await this.conflict(relative, await this.readLocal(relative), remote, "buffer has unsaved changes");
    }
    const { full } = await this.assertNoSymlinkComponents(relative);
    await fs.mkdir(path.dirname(full), { recursive: true });
    const temporary = path.join(path.dirname(full), `.${path.basename(full)}.${process.pid}.livesync-tmp`);
    await fs.writeFile(temporary, remote.data);
    await fs.rename(temporary, full);
    if (Number.isFinite(remote.mtime)) {
      const seconds = Math.max(0, remote.mtime / 1000);
      await fs.utimes(full, seconds, seconds).catch(() => {});
    }
    const local = await this.readLocal(relative);
    this.suppressed.set(relative, { hash: local.hash, expires: Date.now() + 5_000 });
    this.record(relative, local, remote, false);
    await this.stateStore.save();
    this.stats.pulled++;
    this.emit({ event: "applied", action: "write", path: relative, full_path: full });
    return "pulled";
  }

  async deleteLocal(relative, remote) {
    if (this.dirtyBuffers.has(relative)) {
      return await this.conflict(relative, await this.readLocal(relative), remote, "remote deletion conflicts with unsaved buffer");
    }
    const { full } = await this.assertNoSymlinkComponents(relative);
    let trashPath = null;
    try {
      if ((this.config.sync?.remote_delete ?? "trash") === "trash") {
        const candidate = path.join(
          this.config.state_dir,
          "trash",
          this.artifactStamp(),
          ...relative.split("/"),
        );
        await fs.mkdir(path.dirname(candidate), { recursive: true, mode: 0o700 });
        await fs.copyFile(full, candidate);
        await fs.chmod(candidate, 0o600).catch(() => {});
        trashPath = candidate;
      }
      await fs.unlink(full);
    } catch (error) {
      if (error?.code !== "ENOENT") throw error;
    }
    this.suppressed.set(relative, { deleted: true, expires: Date.now() + 5_000 });
    this.record(relative, false, remote, true);
    await this.stateStore.save();
    this.stats.pulled++;
    this.emit({
      event: "applied",
      action: trashPath ? "trash" : "delete",
      path: relative,
      full_path: full,
      trash_path: trashPath,
    });
    return "pulled";
  }

  async conflict(relative, local, remote, reason) {
    const stamp = this.artifactStamp();
    const root = path.join(this.config.state_dir, "conflicts", stamp);
    const target = path.join(root, ...relative.split("/"));
    await fs.mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
    let localPath = null;
    let remotePath = null;
    if (local?.data) {
      localPath = `${target}.local`;
      await fs.writeFile(localPath, local.data, { mode: 0o600 });
    }
    if (remote?.data) {
      remotePath = `${target}.remote`;
      await fs.writeFile(remotePath, remote.data, { mode: 0o600 });
    }
    const metadataPath = `${target}.json`;
    await fs.writeFile(
      metadataPath,
      JSON.stringify({ path: relative, reason, created_at: Date.now() }, null, 2),
      { mode: 0o600 },
    );
    this.stats.conflicts++;
    this.emit({
      event: "conflict",
      path: relative,
      reason,
      local_path: localPath,
      conflict_path: remotePath || metadataPath,
      metadata_path: metadataPath,
    });
    return "conflict";
  }

  async push(relative, options = {}) {
    relative = normaliseRelativePath(relative);
    if (!this.policy.accepts(relative)) return "ignored";
    return await this.enqueue(relative, async () => {
      const local = await this.readLocal(relative);
      const known = this.stateStore.get(relative);
      const remote = this.remoteWithHash(await this.client.get(relative));

      if (remote?.unavailable) return this.skipUnavailable(relative, remote);
      this.unavailable.delete(relative);

      checkSnapshot(options.expected, local, remote, local);
      if (this.dirtyBuffers.has(relative)) {
        return await this.conflict(relative, local, remote, "buffer has unsaved changes; save before pushing");
      }

      if (options.force === true) {
        if (!local) {
          if (!remote || remote.deleted) {
            this.record(relative, false, remote || false, true);
            await this.stateStore.save();
            return "unchanged";
          }
          const ok = await this.client.delete(relative);
          if (!ok) throw new Error(`remote delete failed for ${relative}`);
          this.record(relative, false, remote, true);
          await this.stateStore.save();
          this.stats.pushed++;
          this.emit({ event: "pushed", path: relative, forced: true });
          return "pushed";
        }
        if (remote && !remote.deleted && local.hash === remote.hash) {
          this.record(relative, local, remote, false);
          await this.stateStore.save();
          return "unchanged";
        }
        const saved = this.remoteWithHash(await this.client.put(relative, local.data, local,
          options.expected ? { expected_rev: remote?.rev } : {}));
        this.record(relative, local, saved, false);
        await this.stateStore.save();
        this.stats.pushed++;
        this.emit({ event: "pushed", path: relative, forced: true });
        return "pushed";
      }

      if (!local) {
        if (!known) return "ignored";
        if (!remote || remote.deleted) {
          this.record(relative, false, remote || false, true);
          await this.stateStore.save();
          return "unchanged";
        }
        if (!sameRevision(known, remote)) {
          return await this.conflict(relative, false, remote, "remote changed while local file was deleted");
        }
        const ok = await this.client.delete(relative);
        if (!ok) throw new Error(`remote delete failed for ${relative}`);
        this.record(relative, false, remote, true);
        await this.stateStore.save();
        this.stats.pushed++;
        return "pushed";
      }

      if (remote && !remote.deleted && local.hash === remote.hash) {
        this.record(relative, local, remote, false);
        await this.stateStore.save();
        return "unchanged";
      }
      if (remote && !remote.deleted) {
        if (!known) {
          return await this.conflict(relative, local, remote, "local and remote both exist without a shared baseline");
        }
        const localChanged = local.hash !== known.local_hash;
        const remoteChanged = !sameRevision(known, remote) || remote.hash !== known.remote_hash;
        if (localChanged && remoteChanged) {
          return await this.conflict(relative, local, remote, "local and remote changed concurrently");
        }
        if (remoteChanged) return await this.writeRemote(relative, remote);
      } else if (known && known.deleted !== true) {
        return await this.conflict(relative, local, remote || false, "remote file was deleted");
      }

      let saved;
      try {
        saved = this.remoteWithHash(await this.client.put(relative, local.data, local, {
          expected_rev: remote?.rev,
        }));
      } catch (error) {
        if (error?.code !== "REMOTE_REVISION_CONFLICT") throw error;
        const latest = this.remoteWithHash(await this.client.get(relative));
        return await this.conflict(relative, local, latest, "remote changed during local write");
      }
      this.record(relative, local, saved, false);
      await this.stateStore.save();
      this.stats.pushed++;
      this.emit({ event: "pushed", path: relative });
      return "pushed";
    });
  }

  async pull(relative, suppliedRemote = undefined, options = {}) {
    relative = normaliseRelativePath(relative);
    if (!this.isRemotePathAllowed(relative)) return "ignored";
    return await this.enqueue(relative, async () => {
      const local = await this.readLocal(relative);
      const known = this.stateStore.get(relative);
      const remote = this.remoteWithHash(
        suppliedRemote === undefined ? await this.client.get(relative) : suppliedRemote,
      );

      if (remote?.unavailable) return this.skipUnavailable(relative, remote);
      this.unavailable.delete(relative);

      if (options.force === true) {
        checkSnapshot(options.expected, local, remote, remote);
        if (!remote || remote.deleted) {
          if (!local) {
            this.record(relative, false, remote || false, true);
            await this.stateStore.save();
            return "unchanged";
          }
          return await this.deleteLocal(relative, remote || false);
        }
        if (local && local.hash === remote.hash) {
          this.record(relative, local, remote, false);
          await this.stateStore.save();
          return "unchanged";
        }
        return await this.writeRemote(relative, remote);
      }

      if (!remote || remote.deleted) {
        if (!local) {
          this.record(relative, false, remote || false, true);
          await this.stateStore.save();
          return "unchanged";
        }
        if (!known) return "ignored";
        if (local.hash !== known.local_hash) {
          return await this.conflict(relative, local, remote || false, "remote deletion conflicts with local changes");
        }
        return await this.deleteLocal(relative, remote || false);
      }

      if (!local) return await this.writeRemote(relative, remote);
      if (local.hash === remote.hash) {
        this.record(relative, local, remote, false);
        await this.stateStore.save();
        return "unchanged";
      }
      if (!known) {
        return await this.conflict(relative, local, remote, "local and remote both exist without a shared baseline");
      }
      if (local.hash !== known.local_hash) {
        return await this.conflict(relative, local, remote, "remote change conflicts with local changes");
      }
      return await this.writeRemote(relative, remote);
    });
  }

  async scanLocal(onProgress) {
    const found = new Map();
    const walk = async (directory, prefix = "") => {
      const entries = await fs.readdir(directory, { withFileTypes: true });
      for (const entry of entries) {
        const relative = prefix ? `${prefix}/${entry.name}` : entry.name;
        if (this.policy.excludes(relative)) continue;
        if (entry.isSymbolicLink()) continue;
        const full = path.join(directory, entry.name);
        if (entry.isDirectory()) {
          await walk(full, relative);
        } else if (entry.isFile() && this.policy.accepts(relative)) {
          const local = await this.readLocal(relative);
          if (local) {
            found.set(relative, local);
            if (onProgress && found.size % 100 === 0) onProgress(found.size);
          }
        }
      }
    };
    await walk(this.vault);
    if (onProgress) onProgress(found.size);
    return found;
  }

  async compare(progress) {
    const local = await this.scanLocal((count) => progress?.("local", count));
    const remote = new Map();
    for (const entry of await this.client.enumerate((count) => progress?.("remote", count))) {
      if (this.isRemotePathAllowed(entry.path)) {
        remote.set(entry.path, this.remoteWithHash(entry));
      }
    }

    const differences = [];
    const paths = new Set([...local.keys(), ...remote.keys()]);
    for (const relative of [...paths].sort()) {
      const left = local.get(relative);
      const right = remote.get(relative);
      if (right?.unavailable) {
        differences.push({
          path: relative,
          status: "remote_unreadable",
          local_exists: Boolean(left),
          local_size: left?.size ?? null,
          local_hash: left?.hash ?? null,
          remote_exists: !right.deleted,
          remote_size: right.size ?? null,
          remote_hash: null,
        });
        continue;
      }

      const remoteExists = Boolean(right && !right.deleted);
      if (left && remoteExists && left.hash === right.hash) continue;
      if (!left && !remoteExists) continue;

      differences.push({
        path: relative,
        status: left && remoteExists ? "different" : left ? "local_only" : "remote_only",
        local_exists: Boolean(left),
        local_size: left?.size ?? null,
        local_hash: left?.hash ?? null,
        remote_exists: remoteExists,
        remote_deleted: Boolean(right?.deleted),
        remote_size: remoteExists ? right.size ?? right.data?.byteLength ?? null : null,
        remote_hash: remoteExists ? right.hash ?? null : null,
      });
    }
    return differences;
  }

  async diffContent(relative) {
    relative = normaliseRelativePath(relative);
    if (!this.isRemotePathAllowed(relative)) throw new Error("path is outside the sync scope");
    const local = await this.readLocal(relative);
    const remote = this.remoteWithHash(await this.client.get(relative));
    if (remote?.unavailable) {
      return { path: relative, previewable: false, reason: "remote document is unreadable" };
    }

    const toText = (entry) => {
      if (!entry || entry.deleted) return "";
      const bytes = entry.data;
      if (!bytes || bytes.byteLength > 262_144 || bytes.includes(0)) return null;
      const text = bytes.toString("utf8");
      return Buffer.from(text, "utf8").equals(bytes) ? text : null;
    };
    const localText = toText(local);
    const remoteText = toText(remote);
    if (localText === null || remoteText === null) {
      return { path: relative, expected: snapshot(local, remote), previewable: false,
        reason: "preview supports UTF-8 files up to 256 KiB" };
    }
    return { path: relative, expected: snapshot(local, remote), previewable: true,
      local_text: localText, remote_text: remoteText };
  }

  async syncNow() {
    const summary = { pushed: 0, pulled: 0, conflicts: 0, unchanged: 0, skipped: 0 };
    const local = await this.scanLocal((count) => {
      this.emit({ event: "status", status: { phase: "scanning_local", scanned_local: count } });
    });
    const remote = new Map();
    for (const raw of await this.client.enumerate((count) => {
      this.emit({ event: "status", status: { phase: "scanning_remote", scanned_remote: count } });
    })) {
      if (this.isRemotePathAllowed(raw.path)) remote.set(raw.path, this.remoteWithHash(raw));
    }
    const paths = new Set([
      ...local.keys(),
      ...remote.keys(),
      ...Object.keys(this.stateStore.state.files),
    ]);

    // A path excluded since the last sync is not a deletion on either side.
    const sortedPaths = [...paths].filter((relative) => this.policy.accepts(relative)).sort();
    let current = 0;
    for (const relative of sortedPaths) {
      current++;
      if (current === 1 || current % 50 === 0 || current === sortedPaths.length) {
        this.emit({
          event: "status",
          status: { phase: "syncing", current, total: sortedPaths.length },
        });
      }
      const left = local.get(relative) || false;
      const right = remote.get(relative) || false;
      const known = this.stateStore.get(relative);
      let result = "unchanged";

      if (right?.unavailable) {
        this.skipUnavailable(relative, right);
        summary.skipped++;
        continue;
      }
      this.unavailable.delete(relative);

      if (left && right && !right.deleted) {
        if (left.hash === right.hash) {
          this.record(relative, left, right, false);
          result = "unchanged";
        } else if (!known) {
          result = await this.conflict(relative, left, right, "initial local and remote contents differ");
        } else {
          const localChanged = left.hash !== known.local_hash;
          const remoteChanged = !sameRevision(known, right) || right.hash !== known.remote_hash;
          if (localChanged && remoteChanged) {
            result = await this.conflict(relative, left, right, "local and remote changed while offline");
          } else if (remoteChanged) {
            result = await this.pull(relative, right);
          } else if (localChanged) {
            result = await this.push(relative);
          } else {
            result = await this.conflict(relative, left, right, "state does not match either side");
          }
        }
      } else if (left && (!right || right.deleted)) {
        if (!known || known.deleted) {
          result = await this.push(relative);
        } else if (left.hash === known.local_hash) {
          result = await this.deleteLocal(relative, right || false);
        } else {
          result = await this.conflict(relative, left, right || false, "remote deletion conflicts with offline local change");
        }
      } else if (!left && right && !right.deleted) {
        if (!known || known.deleted) {
          result = await this.pull(relative, right);
        } else if (sameRevision(known, right)) {
          result = await this.push(relative);
        } else {
          result = await this.conflict(relative, false, right, "local deletion conflicts with remote change");
        }
      } else if (known) {
        this.record(relative, false, right || false, true);
      }

      if (result === "conflict") summary.conflicts++;
      else if (result in summary) summary[result]++;
    }
    await this.stateStore.save();
    this.emit({ event: "status", status: this.status() });
    return summary;
  }

  shouldSuppress(relative, action) {
    const item = this.suppressed.get(relative);
    if (!item) return false;
    if (item.expires < Date.now()) {
      this.suppressed.delete(relative);
      return false;
    }
    if (action === "unlink" && item.deleted) {
      this.suppressed.delete(relative);
      return true;
    }
    return false;
  }

  scheduleLocal(action, fullPath) {
    let relative;
    try {
      relative = this.relative(fullPath);
    } catch {
      return;
    }
    if (!this.policy.accepts(relative) || this.shouldSuppress(relative, action)) return;
    const old = this.debounce.get(relative);
    if (old) clearTimeout(old);
    const timer = setTimeout(async () => {
      this.debounce.delete(relative);
      try {
        if (action !== "unlink") {
          const local = await this.readLocal(relative);
          const suppressed = this.suppressed.get(relative);
          if (suppressed && local && suppressed.hash === local.hash && suppressed.expires >= Date.now()) {
            this.suppressed.delete(relative);
            return;
          }
        }
        await this.push(relative);
      } catch (error) {
        this.emit({ event: "error", message: error.message, path: relative });
      }
    }, this.config.sync?.debounce_ms ?? 350);
    this.debounce.set(relative, timer);
  }

  setBufferState(relative, modified) {
    relative = normaliseRelativePath(relative);
    if (modified) this.dirtyBuffers.add(relative);
    else this.dirtyBuffers.delete(relative);
  }

  async start() {
    const baseline = await this.client.info();
    const initial = await this.syncNow();
    this.client.startWatch(baseline.update_seq, async (entry, sequence) => {
      if (!this.isRemotePathAllowed(entry.path)) return;
      try {
        await this.pull(entry.path, this.remoteWithHash(entry));
        if (sequence !== undefined && sequence !== null) {
          this.stateStore.state.remote_since = `${sequence}`;
          await this.stateStore.save();
        }
      } catch (error) {
        this.emit({ event: "error", message: error.message, path: entry.path });
      }
    }, (entry) => this.isRemotePathAllowed(entry.path));

    this.watcher = chokidar.watch(this.vault, {
      ignoreInitial: true,
      persistent: true,
      followSymlinks: false,
      awaitWriteFinish: { stabilityThreshold: 250, pollInterval: 50 },
      ignored: (fullPath, stat) => {
        if (path.resolve(fullPath) === this.vault) return false;
        let relative;
        try {
          relative = this.relative(fullPath);
        } catch {
          return true;
        }
        return stat?.isDirectory() ? this.policy.excludes(relative) : !this.policy.accepts(relative);
      },
    });
    this.watcher.on("add", (file) => this.scheduleLocal("add", file));
    this.watcher.on("change", (file) => this.scheduleLocal("change", file));
    this.watcher.on("unlink", (file) => this.scheduleLocal("unlink", file));
    this.watcher.on("error", (error) => this.emit({ event: "error", message: error.message }));
    return initial;
  }

  async stop() {
    this.stopped = true;
    for (const timer of this.debounce.values()) clearTimeout(timer);
    this.debounce.clear();
    if (this.watcher) await this.watcher.close();
    this.watcher = null;
    await Promise.allSettled([...this.pathQueues.values()]);
    await this.stateStore.save();
    await this.client.close();
  }
}
