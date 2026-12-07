#!/usr/bin/env node
import { mkdir, lstat, open, unlink } from 'node:fs/promises';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { assertSettings, decodeConfiguration, readSettings, safeErrorCode, SettingsError } from './settings.mjs';

export function prepareSettings(raw) {
  assertSettings(raw);
  const settings = structuredClone(raw);
  // New-vault defaults must not silently change an existing database's IDs.
  for (const [key, value] of Object.entries({
    idDerivationVersion: 0, idDerivationKey: '', pathNormalizationVersion: 0,
    encryptInternalMetadata: false, handleFilenameCaseSensitive: false,
  })) {
    if (!Object.hasOwn(settings, key)) settings[key] = value;
  }
  if (!Object.hasOwn(settings, 'chunkSplitterVersion')) {
    settings.chunkSplitterVersion = settings.enableChunkSplitterV2
      ? (settings.useSegmenter ? 'v2-segmenter' : 'v2') : '';
  }
  Object.assign(settings, {
    liveSync: true,
    syncOnSave: true,
    isConfigured: true,
    P2P_Enabled: false,
    P2P_AutoStart: false,
    suspendFileWatching: false,
    suspendParseReplicationResult: false,
    syncInternalFiles: false,
    usePluginSync: false,
    usePluginSyncV2: false,
    resolveConflictsByNewerFile: false,
    writeDocumentsIfConflicted: false,
    disableCheckingConfigMismatch: false,
  });
  return settings;
}

export async function writePreparedSettings(source, output, options = {}) {
  const decoded = await decodeConfiguration(await readSettings(source), options);
  // Upstream v1 ID keys require a configuration wrapper even when a cleartext
  // key is supplied. This importer intentionally supports legacy ID v0 only.
  if (decoded.idDerivationVersion !== undefined && decoded.idDerivationVersion !== 0) {
    throw new SettingsError('import_requires_id_derivation_version_0');
  }
  const settings = prepareSettings(decoded);
  delete settings.encryptedCouchDBConnection;
  delete settings.encryptedPassphrase;
  delete settings.encryptedIdDerivationKey;
  settings.configPassphraseStore = '';
  const directory = path.dirname(path.resolve(output));
  await mkdir(directory, { recursive: true, mode: 0o700 });
  const info = await lstat(directory);
  if (!info.isDirectory() || info.isSymbolicLink() || (info.mode & 0o077) !== 0) {
    throw new SettingsError('output_directory_not_private');
  }
  let file;
  try {
    // Exclusive creation also rejects existing symlinks; no original is replaced.
    file = await open(output, 'wx', 0o600);
  } catch (error) {
    throw new SettingsError(error.code === 'EEXIST' ? 'output_already_exists' : 'output_creation_failed');
  }
  try {
    await file.writeFile(JSON.stringify(settings, null, 2) + '\n', 'utf8');
    await file.sync();
  } catch {
    await file.close();
    await unlink(output).catch(() => {});
    throw new SettingsError('output_write_failed');
  }
  await file.close();
  return { ok: true, prepared: true };
}

export function parsePrepareArgs(args) {
  if (args.length === 2 && args.every((argument) => !argument.startsWith('--'))) {
    return { source: args[0], output: args[1] };
  }
  const values = {};
  for (let index = 0; index < args.length; index += 2) {
    const name = args[index];
    if (!['--source', '--output'].includes(name) || !args[index + 1] || values[name]) {
      throw new SettingsError('usage_prepare_source_output');
    }
    values[name] = args[index + 1];
  }
  if (!values['--source'] || !values['--output']) throw new SettingsError('usage_prepare_source_output');
  return { source: values['--source'], output: values['--output'] };
}

async function main() {
  try {
    const { source, output } = parsePrepareArgs(process.argv.slice(2));
    process.stdout.write(JSON.stringify(await writePreparedSettings(source, output)) + '\n');
  } catch (error) {
    process.stdout.write(JSON.stringify({ ok: false, error: safeErrorCode(error) }) + '\n');
    process.exitCode = 1;
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) await main();
