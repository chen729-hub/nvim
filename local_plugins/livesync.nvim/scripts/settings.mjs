import { createDecipheriv, hkdfSync, pbkdf2 } from 'node:crypto';
import { readFile, stat } from 'node:fs/promises';
import { promisify } from 'node:util';

const derive = promisify(pbkdf2);
const CONFIGURATION_SALT = 'rHGMPtr6oWw7VSa3W3wpa8fT8U';
const CONNECTION_KEYS = [
  'couchDB_URI', 'couchDB_USER', 'couchDB_PASSWORD', 'couchDB_DBNAME',
  'couchDB_CustomHeaders', 'jwtKey', 'jwtKid', 'jwtSub', 'accessKey',
  'secretKey', 'bucket', 'region', 'endpoint', 'bucketCustomHeaders',
  'jwtAlgorithm',
];
const CONNECTION_BOOLEAN_KEYS = ['useJWT', 'useRequestAPI'];

/** Errors are deliberately fixed strings: never include settings or ciphertext. */
export class SettingsError extends Error {
  constructor(code) {
    super(code);
    this.name = 'SettingsError';
    this.code = code;
  }
}

export function assertSettings(value) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    throw new SettingsError('invalid_settings');
  }
  return value;
}

export async function readSettings(filename) {
  try {
    const info = await stat(filename);
    if (!info.isFile() || info.size > 4 * 1024 * 1024) {
      throw new SettingsError('invalid_settings_file');
    }
    return assertSettings(JSON.parse(await readFile(filename, 'utf8')));
  } catch (error) {
    if (error instanceof SettingsError) throw error;
    throw new SettingsError('settings_unreadable');
  }
}

/**
 * Decode the upstream %$ configuration wrapper, never encrypted note content.
 * Layout/parameters: https://github.com/vrtmrz/octagonal-wheels/blob/main/src/encryption/hkdf.ts
 * Password suffix: https://github.com/vrtmrz/livesync-commonlib/blob/main/src/services/base/SettingService.ts
 */
export async function decodeWrappedValue(value, configurationPassphrase = '*') {
  if (typeof value !== 'string') throw new SettingsError('invalid_configuration_value');
  if (!value.startsWith('%$')) throw new SettingsError('unsupported_configuration_wrapper');
  const encoded = value.slice(2);
  if (!/^[A-Za-z0-9+/]*={0,2}$/.test(encoded) || encoded.length % 4 !== 0) {
    throw new SettingsError('invalid_configuration_wrapper');
  }
  const payload = Buffer.from(encoded, 'base64');
  // PBKDF2 salt (32), IV (12), HKDF salt (32), GCM ciphertext and tag (16).
  if (payload.length < 92 || payload.toString('base64') !== encoded) {
    throw new SettingsError('invalid_configuration_wrapper');
  }
  let rootKey;
  let key;
  try {
    rootKey = await derive(configurationPassphrase + CONFIGURATION_SALT,
      payload.subarray(0, 32), 310000, 32, 'sha256');
    key = Buffer.from(hkdfSync('sha256', rootKey, payload.subarray(44, 76), Buffer.alloc(0), 32));
    const cipher = createDecipheriv('aes-256-gcm', key, payload.subarray(32, 44));
    cipher.setAuthTag(payload.subarray(-16));
    return Buffer.concat([cipher.update(payload.subarray(76, -16)), cipher.final()]).toString('utf8');
  } catch {
    throw new SettingsError('configuration_decryption_failed');
  } finally {
    rootKey?.fill(0);
    key?.fill(0);
  }
}

/** Return a decoded copy; persist it only as an explicitly private local file. */
export async function decodeConfiguration(raw, { env = process.env } = {}) {
  assertSettings(raw);
  const settings = structuredClone(raw);
  const store = settings.configPassphraseStore ?? '';
  const configurationPassphrase = store === '' ? '*' : env.LIVESYNC_CONFIG_PASSPHRASE;
  if (typeof configurationPassphrase !== 'string' || configurationPassphrase.length === 0) {
    throw new SettingsError('configuration_passphrase_required');
  }
  if (settings.encryptedCouchDBConnection) {
    let connection;
    try {
      connection = assertSettings(JSON.parse(await decodeWrappedValue(
        settings.encryptedCouchDBConnection, configurationPassphrase)));
    } catch (error) {
      if (error instanceof SettingsError) throw error;
      throw new SettingsError('invalid_connection_configuration');
    }
    for (const key of CONNECTION_KEYS) {
      if (Object.hasOwn(connection, key)) {
        if (typeof connection[key] !== 'string') throw new SettingsError('invalid_connection_configuration');
        settings[key] = connection[key];
      }
    }
    for (const key of CONNECTION_BOOLEAN_KEYS) {
      if (Object.hasOwn(connection, key)) {
        if (typeof connection[key] !== 'boolean') throw new SettingsError('invalid_connection_configuration');
        settings[key] = connection[key];
      }
    }
    if (Object.hasOwn(connection, 'jwtExpDuration')) {
      if (!Number.isFinite(connection.jwtExpDuration) || connection.jwtExpDuration <= 0) {
        throw new SettingsError('invalid_connection_configuration');
      }
      settings.jwtExpDuration = connection.jwtExpDuration;
    }
  }
  if (settings.encryptedPassphrase) {
    settings.passphrase = await decodeWrappedValue(settings.encryptedPassphrase, configurationPassphrase);
  }
  if (settings.encryptedIdDerivationKey) {
    settings.idDerivationKey = await decodeWrappedValue(settings.encryptedIdDerivationKey, configurationPassphrase);
  }
  if (settings.remoteConfigurations) {
    assertSettings(settings.remoteConfigurations);
    for (const profile of Object.values(settings.remoteConfigurations)) {
      assertSettings(profile);
      if (profile.isEncrypted) {
        profile.uri = await decodeWrappedValue(profile.uri, configurationPassphrase);
        profile.isEncrypted = false;
      }
    }
  }
  if (settings.activeConfigurationId) {
    const profile = settings.remoteConfigurations?.[settings.activeConfigurationId];
    if (!profile || typeof profile.uri !== 'string') throw new SettingsError('active_remote_configuration_missing');
    const uri = profile.uri;
    // The official CLI owns all connection-string formats. The probe only
    // understands plain CouchDB URLs and refuses other active providers.
    let parsed;
    try { parsed = new URL(uri.replace(/^sls\+/, '')); }
    catch { throw new SettingsError('unsupported_remote_configuration'); }
    if (!uri.startsWith('sls+https://') || parsed.hash) {
      throw new SettingsError('unsupported_remote_configuration');
    }
    // Official ConnectionString.parseCouchDB stores db in the query; pathname
    // is the reverse proxy prefix, not the database name.
    const database = parsed.searchParams.get('db');
    if (!database) throw new SettingsError('unsupported_remote_configuration');
    try {
      settings.couchDB_USER = decodeURIComponent(parsed.username);
      settings.couchDB_PASSWORD = decodeURIComponent(parsed.password);
      settings.couchDB_DBNAME = database;
    } catch { throw new SettingsError('unsupported_remote_configuration'); }
    parsed.username = '';
    parsed.password = '';
    settings.couchDB_CustomHeaders = parsed.searchParams.get('headers') || '';
    settings.useJWT = parsed.searchParams.get('useJWT') === 'true';
    settings.jwtAlgorithm = parsed.searchParams.get('jwtAlg') || '';
    settings.jwtKey = parsed.searchParams.get('jwtKey') || '';
    settings.jwtKid = parsed.searchParams.get('jwtKid') || '';
    settings.jwtSub = parsed.searchParams.get('jwtSub') || '';
    settings.jwtExpDuration = Number.parseInt(parsed.searchParams.get('jwtExp') || '5', 10);
    settings.useRequestAPI = parsed.searchParams.get('useRequestAPI') === 'true';
    parsed.search = '';
    settings.couchDB_URI = parsed.toString().replace(/\/$/, '');
  }
  return settings;
}

export function safeErrorCode(error) {
  return error instanceof SettingsError ? error.code : 'operation_failed';
}
