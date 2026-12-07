#!/usr/bin/env node

import path from "node:path";
import readline from "node:readline";
import { fileURLToPath } from "node:url";

import { CouchClient } from "./couch-client.mjs";
import { resolveConnection } from "./obsidian-config.mjs";
import { StateStore } from "./state-store.mjs";
import { SyncEngine } from "./sync-engine.mjs";
import { createTransport } from "./transport.mjs";

let protocolWrite = null;
let stderrWrite = null;

function send(message) {
  if (!protocolWrite) throw new Error("bridge protocol is not running");
  protocolWrite(`${JSON.stringify(message)}\n`);
}

function serialisableError(error) {
  if (error instanceof Error) return error.message;
  return String(error);
}

let engine = null;
let client = null;
let startup = null;
let stopping = false;

async function configure(config) {
  send({ event: "status", status: { phase: "connecting" } });
  const options = await resolveConnection(config.connection || {});
  const transport = createTransport({ ...config.connection, url: options.url });
  client = new CouchClient(options, transport, {
    allow_initialize_empty: config.connection?.allow_initialize_empty === true,
  });
  try {
    await client.connect();
    const state = new StateStore(config.state_dir);
    await state.load();
    engine = new SyncEngine(config, client, state, send);
    for (const relative of config.initial_dirty_buffers || []) {
      engine.setBufferState(relative, true);
    }
    const review = config.review_only === true;
    const initial = review ? null : await engine.start();
    send({
      event: "ready",
      database: options.database,
      initial,
      status: { ...engine.status(), phase: review ? "reviewing" : "watching" },
    });
  } catch (error) {
    await client.close().catch(() => {});
    client = null;
    throw error;
  }
}

async function dispatch(method, params) {
  if (startup) await startup;
  if (!engine) throw new Error("bridge is not configured");
  switch (method) {
    case "status":
      return engine.status();
    case "doctor":
      return await client.doctor();
    case "sync_now":
      return await engine.syncNow();
    case "start_watch":
      return await engine.start();
    case "compare":
      return await engine.compare((side, count) => send({ event: "compare_progress", side, count }));
    case "diff_content":
      return await engine.diffContent(params.path);
    case "push":
      return { outcome: await engine.push(params.path, { force: params.force === true, expected: params.expected }) };
    case "pull":
      return { outcome: await engine.pull(params.path, undefined, { force: params.force === true, expected: params.expected }) };
    case "buffer_state":
      engine.setBufferState(params.path, params.modified === true);
      return { ok: true };
    case "stop":
      stopping = true;
      return { ok: true };
    default:
      throw new Error(`unknown method: ${method}`);
  }
}

async function shutdown() {
  if (engine) {
    const current = engine;
    engine = null;
    await current.stop();
  } else if (client) {
    await client.close();
    client = null;
  }
}

export function serve() {
  protocolWrite = process.stdout.write.bind(process.stdout);
  stderrWrite = process.stderr.write.bind(process.stderr);
  for (const method of ["log", "info", "warn", "error", "debug", "dir"]) {
    console[method] = (...values) => {
      stderrWrite(`${values.map((value) => {
        if (value instanceof Error) return value.stack || value.message;
        if (typeof value === "string") return value;
        try { return JSON.stringify(value); } catch { return String(value); }
      }).join(" ")}\n`);
    };
  }

  const input = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  input.on("line", (line) => {
    void (async () => {
      let message;
      try {
        message = JSON.parse(line);
      } catch {
        send({ event: "error", message: "invalid JSON request" });
        return;
      }

      if (message.type === "configure") {
        if (startup) {
          send({ event: "error", message: "bridge is already configured" });
          return;
        }
        startup = configure(message.config).catch((error) => {
          send({ event: "error", message: serialisableError(error) });
          process.exitCode = 1;
          input.close();
          throw error;
        });
        await startup.catch(() => {});
        return;
      }

      if (!message.id || typeof message.method !== "string") {
        send({ event: "error", message: "request requires id and method" });
        return;
      }
      try {
        const result = await dispatch(message.method, message.params || {});
        send({ id: message.id, result });
        if (stopping) input.close();
      } catch (error) {
        send({ id: message.id, error: serialisableError(error) });
      }
    })();
  });
  input.on("close", () => {
    void shutdown().finally(() => {
      process.exit(process.exitCode || 0);
    });
  });
  for (const signal of ["SIGINT", "SIGTERM"]) {
    process.on(signal, () => input.close());
  }
}

const isMain = process.argv[1]
  && path.resolve(process.argv[1]) === path.resolve(fileURLToPath(import.meta.url));

if (isMain) {
  if (process.argv[2] !== "serve") {
    process.stderr.write("Usage: node bridge/cli.mjs serve\n");
    process.exitCode = 2;
  } else {
    serve();
  }
}
