import test from 'node:test';
import assert from 'node:assert/strict';
import { webcrypto } from 'node:crypto';
import { mkdtemp, readFile, writeFile, stat, chmod, rm } from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { decodeWrappedValue, decodeConfiguration, readSettings } from '../scripts/settings.mjs';
import { prepareSettings, writePreparedSettings, parsePrepareArgs } from '../scripts/prepare-settings.mjs';

// Independently encode fixtures using the upstream WebCrypto derivation steps;
// production uses node:crypto PBKDF2/HKDF/Decipher instead.
async function wrap(plaintext, password = '*') {
  const subtle = webcrypto.subtle;
  const salt = Uint8Array.from({ length: 32 }, (_, i) => i);
  const iv = Uint8Array.from({ length: 12 }, (_, i) => i + 64);
  const sessionSalt = Uint8Array.from({ length: 32 }, (_, i) => i + 32);
  const material = await subtle.importKey('raw', new TextEncoder().encode(password + 'rHGMPtr6oWw7VSa3W3wpa8fT8U'), 'PBKDF2', false, ['deriveBits']);
  const master = await subtle.deriveBits({ name: 'PBKDF2', salt, iterations: 310000, hash: 'SHA-256' }, material, 256);
  const hkdf = await subtle.importKey('raw', master, 'HKDF', false, ['deriveKey']);
  const key = await subtle.deriveKey({ name: 'HKDF', salt: sessionSalt, info: new Uint8Array(), hash: 'SHA-256' }, hkdf, { name: 'AES-GCM', length: 256 }, false, ['encrypt']);
  const encrypted = await subtle.encrypt({ name: 'AES-GCM', iv, tagLength: 128 }, key, new TextEncoder().encode(plaintext));
  return '%$' + Buffer.concat([salt, iv, sessionSalt, Buffer.from(encrypted)]).toString('base64');
}

const connection = { couchDB_URI: 'https://example.invalid', couchDB_USER: 'fixture-user', couchDB_PASSWORD: 'fixture-password', couchDB_DBNAME: 'fixture-db' };
const connectionFixture = await wrap(JSON.stringify(connection));
const passphraseFixture = await wrap('测试 🔐 fixture note key');

test('decodes upstream %$ wrapper and plain values without mutating the original', async () => {
  assert.equal(await decodeWrappedValue(passphraseFixture), '测试 🔐 fixture note key');
  assert.equal((await decodeConfiguration({ passphrase: 'plain' })).passphrase, 'plain');
  const raw = { encryptedCouchDBConnection: connectionFixture, encryptedPassphrase: passphraseFixture, encrypt: true, customChunkSize: 7 };
  const before = JSON.stringify(raw);
  const decoded = await decodeConfiguration(raw, { env: {} });
  for (const [key, value] of Object.entries(connection)) assert.equal(decoded[key], value);
  assert.equal(decoded.passphrase, '测试 🔐 fixture note key');
  assert.equal(decoded.customChunkSize, 7);
  assert.equal(JSON.stringify(raw), before);
});

test('authentication rejects wrong keys, changed tags, and unknown wrappers', async () => {
  await assert.rejects(decodeWrappedValue(passphraseFixture, 'wrong'), { code: 'configuration_decryption_failed' });
  const bytes = Buffer.from(passphraseFixture.slice(2), 'base64');
  bytes[bytes.length - 1] ^= 1;
  await assert.rejects(decodeWrappedValue('%$' + bytes.toString('base64')), { code: 'configuration_decryption_failed' });
  await assert.rejects(decodeWrappedValue('%=unsupported'), { code: 'unsupported_configuration_wrapper' });
  await assert.rejects(decodeWrappedValue('["legacy-v1-ciphertext"]'), { code: 'unsupported_configuration_wrapper' });
  await assert.rejects(decodeWrappedValue('%$!!!'), { code: 'invalid_configuration_wrapper' });
  await assert.rejects(decodeWrappedValue('%$AAAA'), { code: 'invalid_configuration_wrapper' });
});

test('protected connection flags retain their types instead of changing authentication', async () => {
  const decoded = await decodeConfiguration({ encryptedCouchDBConnection: await wrap(JSON.stringify({
    ...connection, useJWT: true, useRequestAPI: true, jwtAlgorithm: 'HS256', jwtExpDuration: 10,
  })) });
  assert.equal(decoded.useJWT, true);
  assert.equal(decoded.useRequestAPI, true);
  assert.equal(decoded.jwtAlgorithm, 'HS256');
  assert.equal(decoded.jwtExpDuration, 10);
});

test('custom configuration protection requires an explicit environment passphrase', async () => {
  const raw = { configPassphraseStore: 'LOCALSTORAGE', encrypt: true, encryptedPassphrase: await wrap('note-secret', 'custom-fixture') };
  await assert.rejects(decodeConfiguration(raw, { env: {} }), { code: 'configuration_passphrase_required' });
  assert.equal((await decodeConfiguration(raw, { env: { LIVESYNC_CONFIG_PASSPHRASE: 'custom-fixture' } })).passphrase, 'note-secret');
});

test('active official connection strings use query db and retain proxy prefixes', async () => {
  const uri = 'sls+https://profile-user:profile%40pass@example.invalid/couch?db=vault%2Fone';
  const result = await decodeConfiguration({
    ...connection, activeConfigurationId: 'active',
    remoteConfigurations: { active: { uri: await wrap(uri), isEncrypted: true } },
  }, { env: {} });
  assert.equal(result.couchDB_URI, 'https://example.invalid/couch');
  assert.equal(result.couchDB_DBNAME, 'vault/one');
  assert.equal(result.couchDB_USER, 'profile-user');
  assert.equal(result.couchDB_PASSWORD, 'profile@pass');
  assert.equal(result.remoteConfigurations.active.uri, uri);
  assert.equal(result.remoteConfigurations.active.isEncrypted, false);
});

test('legacy identity and splitter defaults are added only when absent', () => {
  assert.equal(prepareSettings({}).chunkSplitterVersion, '');
  assert.equal(prepareSettings({ enableChunkSplitterV2: true }).chunkSplitterVersion, 'v2');
  assert.equal(prepareSettings({ enableChunkSplitterV2: true, useSegmenter: true }).chunkSplitterVersion, 'v2-segmenter');
  const existing = { idDerivationVersion: 1, pathNormalizationVersion: 1, encryptInternalMetadata: true, chunkSplitterVersion: 'rabin', customChunkSize: 9, hashAlg: 'xxhash64', encrypt: true, usePathObfuscation: true };
  const prepared = prepareSettings(existing);
  for (const [key, value] of Object.entries(existing)) assert.equal(prepared[key], value);
  assert.equal(prepared.resolveConflictsByNewerFile, false);
  assert.equal(prepared.writeDocumentsIfConflicted, false);
  assert.equal(prepared.P2P_Enabled, false);
  assert.equal(prepared.syncInternalFiles, false);
  assert.equal(prepared.liveSync, true);
  assert.equal(prepareSettings({}).idDerivationVersion, 0);
  assert.equal(prepareSettings({}).handleFilenameCaseSensitive, false);
  assert.equal(prepareSettings({}).idDerivationKey, '');
});

test('import writes an exclusive private decoded copy and leaves source bytes intact', async (t) => {
  const directory = await mkdtemp(path.join(os.tmpdir(), 'livesync-settings-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const source = path.join(directory, 'source.json');
  const output = path.join(directory, 'private', 'settings.json');
  const original = JSON.stringify({ encrypt: true, encryptedCouchDBConnection: connectionFixture, encryptedPassphrase: passphraseFixture, E2EEAlgorithm: 'v2', handleFilenameCaseSensitive: true, customChunkSize: 7 });
  await writeFile(source, original, { mode: 0o644 });
  assert.deepEqual(await writePreparedSettings(source, output, { env: {} }), { ok: true, prepared: true });
  assert.equal(await readFile(source, 'utf8'), original);
  assert.equal((await stat(source)).mode & 0o777, 0o644);
  assert.equal((await stat(output)).mode & 0o777, 0o600);
  assert.equal((await stat(path.dirname(output))).mode & 0o777, 0o700);
  const written = await readSettings(output);
  assert.equal(written.passphrase, '测试 🔐 fixture note key');
  assert.equal(written.couchDB_PASSWORD, connection.couchDB_PASSWORD);
  assert.equal(written.encrypt, true);
  assert.equal(written.E2EEAlgorithm, 'v2');
  assert.equal(written.customChunkSize, 7);
  assert.equal(written.handleFilenameCaseSensitive, true);
  assert.equal(Object.hasOwn(written, 'encryptedCouchDBConnection'), false);
  assert.equal(Object.hasOwn(written, 'encryptedPassphrase'), false);
  const firstWrite = await readFile(output, 'utf8');
  await assert.rejects(writePreparedSettings(source, output, { env: {} }), { code: 'output_already_exists' });
  assert.equal(await readFile(output, 'utf8'), firstWrite);
});

test('import refuses public output directories and unsupported ID v1 without creating output', async (t) => {
  const directory = await mkdtemp(path.join(os.tmpdir(), 'livesync-settings-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const source = path.join(directory, 'source.json');
  const output = path.join(directory, 'output.json');
  await writeFile(source, JSON.stringify(connection));
  await chmod(directory, 0o755);
  await assert.rejects(writePreparedSettings(source, output), { code: 'output_directory_not_private' });
  await chmod(directory, 0o700);
  await writeFile(source, JSON.stringify({ ...connection, idDerivationVersion: 1 }));
  await assert.rejects(writePreparedSettings(source, output), { code: 'import_requires_id_derivation_version_0' });
  await assert.rejects(stat(output), { code: 'ENOENT' });
});

test('argument parsing does not accept unknown options or omit required paths', () => {
  assert.deepEqual(parsePrepareArgs(['--source', 'a', '--output', 'b']), { source: 'a', output: 'b' });
  assert.deepEqual(parsePrepareArgs(['a', 'b']), { source: 'a', output: 'b' });
  assert.throws(() => parsePrepareArgs(['--source', 'a']), { code: 'usage_prepare_source_output' });
});

test('legacy encrypted fields are rejected before creating an imported settings file', async (t) => {
  const directory = await mkdtemp(path.join(os.tmpdir(), 'livesync-settings-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const source = path.join(directory, 'source.json');
  const output = path.join(directory, 'output.json');
  await writeFile(source, JSON.stringify({ ...connection, encrypt: true, encryptedPassphrase: '["legacy-v1-ciphertext"]' }));
  await assert.rejects(writePreparedSettings(source, output), { code: 'unsupported_configuration_wrapper' });
  await assert.rejects(stat(output), { code: 'ENOENT' });
});
