import fs from "node:fs/promises";

import { decryptString } from "@vrtmrz/livesync-commonlib/compat/encryption/stringEncryption";
import { SALT_OF_PASSPHRASE } from "@vrtmrz/livesync-commonlib/compat/common/types";

function requireString(value, label) {
  if (typeof value !== "string" || value.trim() === "") {
    throw new Error(`${label} is missing`);
  }
  return value;
}

async function configurationKey(settings, connection) {
  const store = settings.configPassphraseStore ?? "";
  if (store === "") return "*";

  const envName = connection.config_passphrase_env || "NVIM_LIVESYNC_CONFIG_PASSPHRASE";
  const value = process.env[envName];
  if (!value) {
    throw new Error(
      `Obsidian protects its connection settings with ${store}; set ${envName} before starting Neovim`,
    );
  }
  return value;
}

async function decryptConfigurationItem(ciphertext, key) {
  if (!ciphertext) return "";
  return await decryptString(ciphertext, key + SALT_OF_PASSPHRASE);
}

export async function loadObsidianConnection(connection) {
  const dataPath = requireString(connection.data_path, "connection.data_path");
  const settings = JSON.parse(await fs.readFile(dataPath, "utf8"));
  const key = await configurationKey(settings, connection);

  let legacy = {};
  if (settings.encryptedCouchDBConnection) {
    legacy = JSON.parse(
      await decryptConfigurationItem(settings.encryptedCouchDBConnection, key),
    );
  } else {
    legacy = settings;
  }

  const vaultPassphrase = settings.encryptedPassphrase
    ? await decryptConfigurationItem(settings.encryptedPassphrase, key)
    : settings.passphrase || "";
  const idDerivationKey = settings.encryptedIdDerivationKey
    ? await decryptConfigurationItem(settings.encryptedIdDerivationKey, key)
    : settings.idDerivationKey || "";

  const url = requireString(legacy.couchDB_URI, "CouchDB URL").replace(/\/+$/, "");
  const database = connection.database_override
    || requireString(legacy.couchDB_DBNAME, "CouchDB database");

  return {
    url,
    database,
    username: requireString(legacy.couchDB_USER, "CouchDB username"),
    password: requireString(legacy.couchDB_PASSWORD, "CouchDB password"),
    passphrase: settings.encrypt ? vaultPassphrase : undefined,
    obfuscatePassphrase: settings.usePathObfuscation ? vaultPassphrase : undefined,
    idDerivationVersion: settings.idDerivationVersion === 1 ? 1 : 0,
    idDerivationKey: idDerivationKey || undefined,
    encryptInternalMetadata: settings.encryptInternalMetadata === true,
    useDynamicIterationCount: settings.useDynamicIterationCount === true,
    customChunkSize: settings.customChunkSize,
    minimumChunkSize: settings.minimumChunkSize,
    hashAlg: settings.hashAlg,
    useEden: settings.useEden,
    maxChunksInEden: settings.maxChunksInEden,
    maxTotalLengthInEden: settings.maxTotalLengthInEden,
    maxAgeInEden: settings.maxAgeInEden,
    enableChunkSplitterV2: settings.enableChunkSplitterV2,
    enableCompression: settings.enableCompression,
    handleFilenameCaseSensitive: settings.handleFilenameCaseSensitive,
    doNotUseFixedRevisionForChunks: settings.doNotUseFixedRevisionForChunks,
    chunkSplitterVersion: settings.chunkSplitterVersion,
    E2EEAlgorithm: settings.E2EEAlgorithm,
  };
}

export function loadExplicitConnection(connection) {
  const read = (field, envField) => {
    if (connection[field]) return connection[field];
    if (connection[envField]) return process.env[connection[envField]];
    return undefined;
  };
  return {
    url: requireString(read("url", "url_env"), "connection.url").replace(/\/+$/, ""),
    database: requireString(read("database", "database_env"), "connection.database"),
    username: requireString(read("username", "username_env"), "connection.username"),
    password: requireString(read("password", "password_env"), "connection.password"),
    passphrase: read("passphrase", "passphrase_env") || undefined,
    obfuscatePassphrase: read("obfuscate_passphrase", "obfuscate_passphrase_env") || undefined,
    idDerivationVersion: connection.id_derivation_version === 1 ? 1 : 0,
    idDerivationKey: read("id_derivation_key", "id_derivation_key_env") || undefined,
    encryptInternalMetadata: connection.encrypt_internal_metadata === true,
    customChunkSize: connection.custom_chunk_size,
    minimumChunkSize: connection.minimum_chunk_size,
    hashAlg: connection.hash_alg,
    enableCompression: connection.enable_compression,
    chunkSplitterVersion: connection.chunk_splitter_version,
    E2EEAlgorithm: connection.e2ee_algorithm,
  };
}

export async function resolveConnection(connection) {
  if (connection.source === "obsidian_data") {
    return await loadObsidianConnection(connection);
  }
  if (connection.source === "explicit") {
    return loadExplicitConnection(connection);
  }
  throw new Error("connection.source must be obsidian_data or explicit");
}

