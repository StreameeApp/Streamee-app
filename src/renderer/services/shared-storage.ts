import { invoke } from '@tauri-apps/api/core';

const SHARED_STORAGE_SETTING_KEY = 'sharedRendererStorageV1';
const LOCAL_BACKUP_KEY = 'streamee-shared-storage-backup-v1';
const PATCH_FLAG = '__streameeSharedStoragePatchedV1';
const STARTUP_SYNC_TIMEOUT_MS = 3_000;
// Local time of the newest change in this origin. It has no "streamee-" prefix
// because it must not be part of the snapshot.
const LOCAL_CHANGE_KEY = 'shared-storage-changed-at-v1';
const SAVE_DELAY_MS = 1_000;
// Playback changes the store every few seconds, and each save writes the whole
// snapshot (about 1 MB). WebView2 also writes localStorage to disk late, so a
// power failure can lose the changes of this interval.
const SAVE_MIN_INTERVAL_MS = 30_000;

const withStartupTimeout = <T>(operation: Promise<T>): Promise<T> => new Promise((resolve, reject) => {
  const timeoutId = window.setTimeout(() => {
    reject(new Error(`Shared storage startup synchronization timed out after ${STARTUP_SYNC_TIMEOUT_MS}ms`));
  }, STARTUP_SYNC_TIMEOUT_MS);

  operation.then(
    (value) => {
      window.clearTimeout(timeoutId);
      resolve(value);
    },
    (error) => {
      window.clearTimeout(timeoutId);
      reject(error);
    },
  );
});

interface SharedStorageSnapshot {
  version: 1;
  updatedAt: string;
  entries: Record<string, string>;
}

const isSharedKey = (key: string) => key.startsWith('streamee-') && key !== LOCAL_BACKUP_KEY;

const readSharedEntries = (): Record<string, string> => {
  const entries: Record<string, string> = {};
  const keys = Array.from({ length: localStorage.length }, (_, index) => localStorage.key(index))
    .filter((key): key is string => !!key && isSharedKey(key))
    .sort();

  for (const key of keys) {
    const value = localStorage.getItem(key);
    if (value !== null) {
      entries[key] = value;
    }
  }

  return entries;
};

const serializeSnapshot = (entries = readSharedEntries()): string => JSON.stringify({
  version: 1,
  updatedAt: new Date().toISOString(),
  entries,
} satisfies SharedStorageSnapshot);

// The app can stop before the last changes reach the snapshot. This origin's
// data is then the newer copy and must not be replaced.
const localChangesAreNewer = (
  localEntries: Record<string, string>,
  snapshot: SharedStorageSnapshot,
): boolean => {
  if (Object.keys(localEntries).length === 0) return false;
  const changedAt = Date.parse(localStorage.getItem(LOCAL_CHANGE_KEY) ?? '');
  const savedAt = Date.parse(snapshot.updatedAt);
  return Number.isFinite(changedAt) && (!Number.isFinite(savedAt) || changedAt > savedAt);
};

const parseSnapshot = (raw: string): SharedStorageSnapshot | null => {
  try {
    const parsed = JSON.parse(raw) as Partial<SharedStorageSnapshot>;
    if (
      parsed.version !== 1 ||
      !parsed.entries ||
      typeof parsed.entries !== 'object' ||
      Array.isArray(parsed.entries)
    ) {
      return null;
    }

    const entries: Record<string, string> = {};
    for (const [key, value] of Object.entries(parsed.entries)) {
      if (isSharedKey(key) && typeof value === 'string') {
        entries[key] = value;
      }
    }

    return {
      version: 1,
      updatedAt: typeof parsed.updatedAt === 'string' ? parsed.updatedAt : new Date(0).toISOString(),
      entries,
    };
  } catch {
    return null;
  }
};

const entriesMatch = (left: Record<string, string>, right: Record<string, string>) => {
  const leftKeys = Object.keys(left).sort();
  const rightKeys = Object.keys(right).sort();
  return leftKeys.length === rightKeys.length && leftKeys.every((key, index) => (
    key === rightKeys[index] && left[key] === right[key]
  ));
};

const replaceSharedEntries = (entries: Record<string, string>) => {
  const existingKeys = Array.from({ length: localStorage.length }, (_, index) => localStorage.key(index))
    .filter((key): key is string => !!key && isSharedKey(key));

  existingKeys.forEach((key) => localStorage.removeItem(key));
  Object.entries(entries).forEach(([key, value]) => localStorage.setItem(key, value));
};

const saveOriginBackupOnce = (entries: Record<string, string>) => {
  if (Object.keys(entries).length === 0 || localStorage.getItem(LOCAL_BACKUP_KEY) !== null) {
    return;
  }

  localStorage.setItem(LOCAL_BACKUP_KEY, JSON.stringify({
    version: 1,
    capturedAt: new Date().toISOString(),
    origin: window.location.origin,
    entries,
  }));
};

const installStorageMirror = () => {
  const patchedWindow = window as unknown as Record<string, unknown>;
  if (patchedWindow[PATCH_FLAG]) {
    return;
  }
  patchedWindow[PATCH_FLAG] = true;

  const originalSetItem = Storage.prototype.setItem;
  const originalRemoveItem = Storage.prototype.removeItem;
  const originalClear = Storage.prototype.clear;
  let saveTimer: number | null = null;
  let writeChain: Promise<unknown> = Promise.resolve();
  let lastSaveAt = Number.NEGATIVE_INFINITY;
  let lastSavedEntries: string | null = null;

  const flushSave = () => {
    if (saveTimer !== null) {
      window.clearTimeout(saveTimer);
      saveTimer = null;
    }

    const entries = readSharedEntries();
    const serializedEntries = JSON.stringify(entries);
    if (serializedEntries === lastSavedEntries) return;
    lastSavedEntries = serializedEntries;
    lastSaveAt = Date.now();

    const value = serializeSnapshot(entries);
    writeChain = writeChain
      .catch(() => undefined)
      .then(() => invoke<void>('set_setting', { key: SHARED_STORAGE_SETTING_KEY, value }))
      .catch((error) => {
        // Let the next change write these entries again.
        lastSavedEntries = null;
        console.error('[Storage] Failed to save AppData snapshot:', error);
      });
  };

  const scheduleSave = () => {
    originalSetItem.call(window.localStorage, LOCAL_CHANGE_KEY, new Date().toISOString());
    // Keep a pending timer: more changes must not delay the save.
    if (saveTimer !== null) return;

    const delay = Math.max(SAVE_DELAY_MS, lastSaveAt + SAVE_MIN_INTERVAL_MS - Date.now());
    saveTimer = window.setTimeout(flushSave, delay);
  };

  Storage.prototype.setItem = function setItem(key: string, value: string) {
    originalSetItem.call(this, key, value);
    if (this === window.localStorage && isSharedKey(key)) {
      scheduleSave();
    }
  };

  Storage.prototype.removeItem = function removeItem(key: string) {
    originalRemoveItem.call(this, key);
    if (this === window.localStorage && isSharedKey(key)) {
      scheduleSave();
    }
  };

  Storage.prototype.clear = function clear() {
    const shouldSave = this === window.localStorage && Object.keys(readSharedEntries()).length > 0;
    originalClear.call(this);
    if (shouldSave) {
      scheduleSave();
    }
  };

  window.addEventListener('pagehide', flushSave);
};

export const initializeSharedRendererStorage = async () => {
  const localEntries = readSharedEntries();

  try {
    const rawSnapshot = await withStartupTimeout(
      invoke<string | null>('get_setting', { key: SHARED_STORAGE_SETTING_KEY }),
    );
    const sharedSnapshot = rawSnapshot ? parseSnapshot(rawSnapshot) : null;

    if (sharedSnapshot && !localChangesAreNewer(localEntries, sharedSnapshot)) {
      if (!entriesMatch(localEntries, sharedSnapshot.entries)) {
        saveOriginBackupOnce(localEntries);
        replaceSharedEntries(sharedSnapshot.entries);
      }
    } else {
      await withStartupTimeout(
        invoke<void>('set_setting', {
          key: SHARED_STORAGE_SETTING_KEY,
          value: serializeSnapshot(),
        }),
      );
    }
  } catch (error) {
    console.error('[Storage] Startup synchronization failed; using this origin\'s local data:', error);
  }

  installStorageMirror();
};
