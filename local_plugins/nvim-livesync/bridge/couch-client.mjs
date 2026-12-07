import { SafeFileManipulator } from "./file-manipulator.mjs";
import {
  MILESTONE_DOCID,
  VERSIONING_DOCID,
} from "@vrtmrz/livesync-commonlib/compat/common/types";
import {
  createBinaryBlob,
  createTextBlob,
  getDocData,
} from "@vrtmrz/livesync-commonlib/compat/common/utils";
import { decodeBinary } from "@vrtmrz/livesync-commonlib/compat/string_and_binary/convert";
import { isPlainText } from "@vrtmrz/livesync-commonlib/compat/string_and_binary/path";

function withTimeout(promise, milliseconds, label) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`${label} timed out after ${milliseconds}ms`)), milliseconds);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

function basicAuth(username, password) {
  return `Basic ${Buffer.from(`${username}:${password}`, "utf8").toString("base64")}`;
}

function encodeDocumentPath(id) {
  return id.split("/").map((part) => encodeURIComponent(part)).join("/");
}

export class ConcurrentRemoteUpdateError extends Error {
  constructor(pathname) {
    super(`remote revision changed while writing ${pathname}`);
    this.name = "ConcurrentRemoteUpdateError";
    this.code = "REMOTE_REVISION_CONFLICT";
  }
}

export class CouchClient {
  constructor(options, transport, safety = {}) {
    this.options = options;
    this.transport = transport;
    this.safety = safety;
    this.manipulator = null;
    this.preflight = null;
  }

  databaseUrl() {
    return `${this.options.url.replace(/\/+$/, "")}/${encodeURIComponent(this.options.database)}`;
  }

  async request(pathname = "") {
    const response = await this.transport.fetch(`${this.databaseUrl()}${pathname}`, {
      headers: {
        Authorization: basicAuth(this.options.username, this.options.password),
        Accept: "application/json",
      },
      signal: AbortSignal.timeout(12_000),
    });
    const text = await response.text();
    let body = null;
    if (text) {
      try {
        body = JSON.parse(text);
      } catch {
        throw new Error(`CouchDB returned non-JSON HTTP ${response.status}`);
      }
    }
    return { response, body };
  }

  async probe() {
    const database = await this.request();
    if (!database.response.ok) {
      throw new Error(`CouchDB database probe failed with HTTP ${database.response.status}`);
    }
    const version = await this.request(`/${encodeDocumentPath(VERSIONING_DOCID)}`);
    const milestone = await this.request(`/${encodeDocumentPath(MILESTONE_DOCID)}`);
    const docCount = Number(database.body?.doc_count ?? 0);

    if (docCount === 0 && this.safety.allow_initialize_empty !== true) {
      throw new Error(
        "remote database is empty; initialise it from Obsidian first or explicitly set allow_initialize_empty=true for a disposable test database",
      );
    }
    this.preflight = {
      db_name: database.body?.db_name,
      doc_count: docCount,
      update_seq: database.body?.update_seq,
      version: version.response.ok ? version.body : null,
      milestone: milestone.response.ok ? milestone.body : null,
    };
    return this.preflight;
  }

  async connect() {
    await this.probe();
    this.manipulator = new SafeFileManipulator(this.options, {
      fetch: this.transport.fetch,
    });
    await withTimeout(this.manipulator.ready.promise, 20_000, "LiveSync initialisation");
    return this;
  }

  async info() {
    return await this.manipulator.liveSyncLocalDB.localDatabase.info();
  }

  async doctor() {
    const info = await this.info();
    const version = await this.manipulator.rawGet(VERSIONING_DOCID);
    const milestone = await this.manipulator.rawGet(MILESTONE_DOCID);
    return {
      connected: true,
      database: this.options.database,
      doc_count: info.doc_count,
      update_seq: info.update_seq,
      version: version ? version.version : null,
      used_features: version?.used_features ?? [],
      milestone_present: Boolean(milestone),
      encrypted: Boolean(this.options.passphrase),
      path_obfuscation: Boolean(this.options.obfuscatePassphrase),
      id_derivation_version: this.options.idDerivationVersion ?? 0,
    };
  }

  decodeEntry(entry) {
    const deleted = Boolean(entry.deleted || entry._deleted);
    let bytes = Buffer.alloc(0);
    let readError = entry.unavailable ? entry.read_error : null;
    if (!deleted && !entry.unavailable) {
      try {
        bytes = entry.type === "plain"
          ? Buffer.from(getDocData(entry.data), "utf8")
          : Buffer.from(new Uint8Array(decodeBinary(entry.data)));
      } catch (error) {
        readError = error.message || "could not decode remote document";
      }
    }
    return {
      path: entry.path,
      ctime: entry.ctime,
      mtime: entry.mtime,
      size: entry.size,
      deleted,
      rev: entry._rev,
      data: bytes,
      ...(!deleted && (entry.unavailable || readError)
        ? { unavailable: true, read_error: readError || "could not load remote document" }
        : {}),
    };
  }

  async get(pathname) {
    const meta = await this.manipulator.rawGet(await this.manipulator.path2id(pathname));
    return meta === false ? false : this.decodeEntry(await this.manipulator.getByMeta(meta));
  }

  async put(pathname, bytes, info, safety = {}) {
    const plain = isPlainText(pathname);
    const blob = plain
      ? createTextBlob(Buffer.from(bytes).toString("utf8"))
      : createBinaryBlob(new Uint8Array(bytes));
    const fileInfo = { ctime: info.ctime, mtime: info.mtime, size: bytes.byteLength };
    let ok;
    if (safety.expected_rev) {
      const type = plain ? "plain" : "newnote";
      const result = await this.manipulator.liveSyncLocalDB.putDBEntryWithLiveBaseRevision({
        _id: await this.manipulator.path2id(pathname),
        path: pathname,
        data: blob,
        ...fileInfo,
        type,
        datatype: type,
        eden: {},
        children: [],
      }, safety.expected_rev, false);
      if (result === false) throw new ConcurrentRemoteUpdateError(pathname);
      ok = true;
    } else {
      ok = await this.manipulator.put(
        pathname,
        blob,
        fileInfo,
        plain ? "plain" : "newnote",
      );
    }
    if (!ok) throw new Error(`LiveSync rejected put for ${pathname}`);
    return await this.get(pathname);
  }

  async delete(pathname) {
    return await this.manipulator.delete(pathname);
  }

  async enumerate(onProgress) {
    const entries = [];
    // Metadata enumeration must survive an individual content-load failure.
    for await (const meta of this.manipulator.enumerateAllNormalDocs({ metaOnly: true })) {
      entries.push(this.decodeEntry(await this.manipulator.getByMeta(meta)));
      if (onProgress && entries.length % 100 === 0) onProgress(entries.length);
    }
    if (onProgress) onProgress(entries.length);
    return entries;
  }

  startWatch(since, callback, interested) {
    this.manipulator.since = `${since || "now"}`;
    const started = this.manipulator.beginWatch(async (entry, sequence) => {
      const decoded = this.decodeEntry(entry);
      if (!interested || interested(decoded)) {
        await callback(decoded, sequence);
      }
    });
    if (started === false) throw new Error("remote watch is already running");
  }

  async close() {
    try {
      if (this.manipulator) {
        this.manipulator.endWatch();
        await this.manipulator.close();
      }
    } finally {
      this.manipulator = null;
      await this.transport.close();
    }
  }
}
