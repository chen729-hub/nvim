#!/usr/bin/env node
import { spawn } from 'node:child_process';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { decodeConfiguration, readSettings, safeErrorCode, SettingsError } from './settings.mjs';

const MAX_BYTES = 256 * 1024;

export class ProbeError extends SettingsError {
  constructor(code, status) {
    super(code);
    this.status = status;
  }
}

function curlQuoted(value) {
  return '"' + value.replace(/\\/g, '\\\\').replace(/"/g, '\\"') + '"';
}

/** curl inherits proxy variables; credentials and request URLs travel on stdin. */
export function curlTransport({ url, authorization, timeoutMs, env = process.env, spawnProcess = spawn }) {
  return new Promise((resolve, reject) => {
    const child = spawnProcess('curl', ['--disable', '--config', '-'], {
      env, stdio: ['pipe', 'pipe', 'pipe'],
    });
    let settled = false;
    let output = Buffer.alloc(0);
    const fail = (code) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      child.kill('SIGKILL');
      reject(new ProbeError(code));
    };
    const timer = setTimeout(() => fail('request_timeout'), timeoutMs);
    child.on('error', () => fail('transport_unavailable'));
    child.stdin.on('error', () => {});
    child.stdout.on('data', (chunk) => {
      if (output.length + chunk.length > MAX_BYTES + 5) return fail('response_too_large');
      output = Buffer.concat([output, chunk]);
    });
    // Never forward curl diagnostics: a proxy/server message can contain secrets.
    child.stderr.resume();
    child.on('close', (code) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (code !== 0) {
        reject(new ProbeError(code === 28 ? 'request_timeout' : 'connection_failed'));
        return;
      }
      const text = output.toString('utf8');
      const split = text.lastIndexOf('\n');
      const status = Number(text.slice(split + 1));
      if (split < 0 || !Number.isInteger(status) || status < 100 || status > 599) {
        reject(new ProbeError('invalid_http_response'));
        return;
      }
      resolve({ status, body: text.slice(0, split) });
    });
    child.stdin.end([
      'silent', 'show-error', 'request = "GET"', 'proto = "=https"',
      'url = ' + curlQuoted(url),
      'header = ' + curlQuoted('Authorization: ' + authorization),
      'header = "Accept: application/json"',
      'connect-timeout = ' + curlQuoted(String(Math.min(timeoutMs / 1000, 5))),
      'max-time = ' + curlQuoted(String(timeoutMs / 1000)),
      'max-filesize = ' + curlQuoted(String(MAX_BYTES)),
      'write-out = "\\n%{http_code}"',
      '',
    ].join('\n'));
  });
}

function connectionDetails(settings) {
  if (settings.useJWT || settings.couchDB_CustomHeaders?.trim()) {
    throw new ProbeError('unsupported_authentication_configuration');
  }
  const { couchDB_URI: uri, couchDB_DBNAME: database, couchDB_USER: username, couchDB_PASSWORD: password } = settings;
  if ([uri, database, username, password].some((value) => typeof value !== 'string') || !database || !username) {
    throw new ProbeError('connection_configuration_missing');
  }
  if (username.includes(':') || [uri, database, username, password].some((value) => /[\r\n\0]/.test(value))) {
    throw new ProbeError('invalid_connection_configuration');
  }
  let root;
  try { root = new URL(uri); }
  catch { throw new ProbeError('invalid_server_url'); }
  if (root.protocol !== 'https:' || root.username || root.password || root.search || root.hash) {
    throw new ProbeError('https_server_url_required');
  }
  const base = root.toString().replace(/\/+$/, '');
  return { base, database, username, authorization: 'Basic ' + Buffer.from(username + ':' + password).toString('base64') };
}

export async function probeSettings(raw, { transport = curlTransport, env = process.env, now = Date.now, timeoutMs = 8000 } = {}) {
  const deadline = now() + Math.min(Math.max(timeoutMs, 1), 8000);
  const settings = await decodeConfiguration(raw, { env });
  const { base, database, username, authorization } = connectionDetails(settings);
  async function get(suffix) {
    const remaining = deadline - now();
    if (remaining <= 0) throw new ProbeError('request_timeout');
    const response = await transport({ url: base + suffix, authorization, timeoutMs: remaining, env });
    if (response.status === 401) throw new ProbeError('authentication_failed', 401);
    if (response.status === 403) throw new ProbeError('access_denied', 403);
    if (response.status >= 300 && response.status < 400) throw new ProbeError('redirect_refused', response.status);
    if (response.status !== 200) throw new ProbeError('unexpected_http_status', response.status);
    if (typeof response.body !== 'string' || Buffer.byteLength(response.body) > MAX_BYTES) {
      throw new ProbeError('invalid_http_response');
    }
    try {
      const data = JSON.parse(response.body);
      if (!data || typeof data !== 'object' || Array.isArray(data)) throw new Error();
      return data;
    } catch { throw new ProbeError('invalid_json_response'); }
  }
  const root = await get('/');
  if (root.couchdb !== 'Welcome') throw new ProbeError('not_couchdb');
  const session = await get('/_session');
  if (session.userCtx?.name !== username) throw new ProbeError('authenticated_identity_mismatch');
  const info = await get('/' + encodeURIComponent(database));
  if (info.db_name !== database) throw new ProbeError('database_identity_mismatch');
  const summary = { ok: true, authenticated: true, databaseAccessible: true };
  if (typeof root.version === 'string' && /^[0-9][0-9A-Za-z.+-]{0,40}$/.test(root.version)) summary.version = root.version;
  if (Number.isSafeInteger(info.doc_count) && info.doc_count >= 0) summary.documentCount = info.doc_count;
  return summary;
}

export async function runProbe(args, options = {}) {
  if (args.length !== 2 || args[0] !== '--settings' || !args[1]) {
    throw new ProbeError('usage_probe_settings');
  }
  return probeSettings(await readSettings(args[1]), options);
}

async function main() {
  try {
    process.stdout.write(JSON.stringify(await runProbe(process.argv.slice(2))) + '\n');
  } catch (error) {
    const result = { ok: false, error: safeErrorCode(error) };
    if (error instanceof ProbeError && error.status) result.status = error.status;
    process.stdout.write(JSON.stringify(result) + '\n');
    process.exitCode = 1;
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) await main();
