import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { PassThrough } from 'node:stream';
import { curlTransport, probeSettings, runProbe } from '../scripts/probe.mjs';
import { safeErrorCode } from '../scripts/settings.mjs';

const settings = {
  couchDB_URI: 'https://example.invalid/prefix', couchDB_DBNAME: 'test/vault',
  couchDB_USER: 'fixture-user', couchDB_PASSWORD: 'fixture-password',
};
const good = [
  { couchdb: 'Welcome', version: '3.4.2' },
  { ok: true, userCtx: { name: 'fixture-user' } },
  { db_name: 'test/vault', doc_count: 12 },
];

function mocked(responses = good) {
  const requests = [];
  const transport = async (request) => {
    requests.push(request);
    const response = responses[requests.length - 1];
    return response?.status ? response : { status: 200, body: JSON.stringify(response) };
  };
  return { transport, requests };
}

test('probe authenticates the expected identity and database using three GET-only requests', async () => {
  const { transport, requests } = mocked();
  const env = { HTTPS_PROXY: 'http://127.0.0.1:9999', NO_PROXY: 'localhost' };
  const summary = await probeSettings(settings, { transport, env });
  assert.deepEqual(summary, { ok: true, authenticated: true, databaseAccessible: true, version: '3.4.2', documentCount: 12 });
  assert.deepEqual(requests.map((request) => request.url), [
    'https://example.invalid/prefix/', 'https://example.invalid/prefix/_session',
    'https://example.invalid/prefix/test%2Fvault',
  ]);
  for (const request of requests) {
    assert.equal(request.env, env);
    assert.equal(request.authorization, 'Basic ' + Buffer.from('fixture-user:fixture-password').toString('base64'));
    assert.ok(request.timeoutMs > 0 && request.timeoutMs <= 8000);
  }
  assert.equal(JSON.stringify(summary).includes('fixture-'), false);
});

test('authentication, authorization and redirects stop immediately', async () => {
  for (const [status, code] of [[401, 'authentication_failed'], [403, 'access_denied'], [302, 'redirect_refused']]) {
    const { transport, requests } = mocked([{ status, body: 'secret response must not appear in errors' }]);
    await assert.rejects(probeSettings(settings, { transport }), { code, status });
    assert.equal(requests.length, 1);
  }
});

test('wrong authenticated user or database is a failure even on HTTP 200', async () => {
  const anonymous = mocked([good[0], { userCtx: { name: null } }]);
  await assert.rejects(probeSettings(settings, anonymous), { code: 'authenticated_identity_mismatch' });
  assert.equal(anonymous.requests.length, 2);
  const wrongDatabase = mocked([good[0], good[1], { db_name: 'other' }]);
  await assert.rejects(probeSettings(settings, wrongDatabase), { code: 'database_identity_mismatch' });
});

test('unsafe URLs and unsupported auth fail before network access', async () => {
  for (const uri of ['http://example.invalid', 'https://user:pass@example.invalid', 'https://example.invalid?token=secret']) {
    const { transport, requests } = mocked();
    await assert.rejects(probeSettings({ ...settings, couchDB_URI: uri }, { transport }), { code: 'https_server_url_required' });
    assert.equal(requests.length, 0);
  }
  await assert.rejects(probeSettings({ ...settings, useJWT: true }, mocked()), { code: 'unsupported_authentication_configuration' });
});

test('the deadline applies across all requests, not eight seconds per endpoint', async () => {
  let clock = 0;
  const requests = [];
  const transport = async (request) => {
    requests.push(request);
    clock += 5000;
    return { status: 200, body: JSON.stringify(good[requests.length - 1]) };
  };
  await assert.rejects(probeSettings(settings, { transport, now: () => clock }), { code: 'request_timeout' });
  assert.deepEqual(requests.map((request) => request.timeoutMs), [8000, 3000]);
});

test('malformed or oversized responses never become raw diagnostic output', async () => {
  await assert.rejects(probeSettings(settings, mocked([{ status: 200, body: 'password-looking malformed JSON' }])), { code: 'invalid_json_response' });
  await assert.rejects(probeSettings(settings, mocked([{ status: 200, body: 'x'.repeat(300000) }])), { code: 'invalid_http_response' });
  assert.equal(safeErrorCode(new Error('server echoed a secret')), 'operation_failed');
  await assert.rejects(runProbe(['--settings']), { code: 'usage_probe_settings' });
});

test('curl receives credentials only through stdin and inherits proxy settings', async () => {
  const child = new EventEmitter();
  child.stdin = new PassThrough();
  child.stdout = new PassThrough();
  child.stderr = new PassThrough();
  child.kill = () => {};
  let configuration = '';
  let invocation;
  child.stdin.on('data', (chunk) => { configuration += chunk.toString(); });
  child.stdin.on('finish', () => {
    child.stderr.end('must never forward this server diagnostic');
    child.stdout.end('{"couchdb":"Welcome"}\n200');
    setImmediate(() => child.emit('close', 0));
  });
  const env = { HTTPS_PROXY: 'http://proxy.invalid:8080' };
  const response = await curlTransport({
    url: 'https://example.invalid/', authorization: 'Basic secret-fixture', timeoutMs: 1000, env,
    spawnProcess: (...args) => { invocation = args; return child; },
  });
  assert.equal(response.status, 200);
  assert.deepEqual(invocation.slice(0, 2), ['curl', ['--disable', '--config', '-']]);
  assert.equal(invocation[2].env, env);
  assert.equal(JSON.stringify(invocation).includes('secret-fixture'), false);
  assert.match(configuration, /request = "GET"/);
  assert.match(configuration, /Authorization: Basic secret-fixture/);
  assert.match(configuration, /proto = "=https"/);
  assert.doesNotMatch(configuration, /location|insecure|noproxy/);
});
