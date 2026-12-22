import { NativeModules } from 'react-native';

const { KioskModule } = NativeModules;

const STORE_PATH = 'freekiosk_keychain.json';
const DEFAULT_SERVICE = 'default';

interface StoredEntry {
  username: string;
  password: string;
  service: string;
}

export const ACCESSIBLE = {
  WHEN_UNLOCKED: 'AccessibleWhenUnlocked',
  AFTER_FIRST_UNLOCK: 'AccessibleAfterFirstUnlock',
  ALWAYS: 'AccessibleAlways',
  WHEN_PASSCODE_SET_THIS_DEVICE_ONLY: 'AccessibleWhenPasscodeSetThisDeviceOnly',
  WHEN_UNLOCKED_THIS_DEVICE_ONLY: 'AccessibleWhenUnlockedThisDeviceOnly',
  AFTER_FIRST_UNLOCK_THIS_DEVICE_ONLY: 'AccessibleAfterFirstUnlockThisDeviceOnly',
  ALWAYS_THIS_DEVICE_ONLY: 'AccessibleAlwaysThisDeviceOnly',
} as const;

let cache: Record<string, StoredEntry> | null = null;
let initPromise: Promise<Record<string, StoredEntry>> | null = null;

async function loadStore(): Promise<Record<string, StoredEntry>> {
  if (cache) return cache;
  if (initPromise) return initPromise;

  initPromise = (async () => {
    try {
      const exists = await KioskModule.fileExists(STORE_PATH);
      if (exists) {
        const raw = await KioskModule.readFile(STORE_PATH);
        const parsed = JSON.parse(raw);
        if (parsed && typeof parsed === 'object') {
          cache = parsed as Record<string, StoredEntry>;
          return cache;
        }
      }
    } catch {
      // Ignore corrupt or missing file and start fresh.
    }
    cache = {};
    return cache;
  })();

  return initPromise;
}

async function persistStore(store: Record<string, StoredEntry>): Promise<void> {
  await KioskModule.writeFile(STORE_PATH, JSON.stringify(store));
}

function serviceKey(options?: { service?: string }): string {
  return options?.service || DEFAULT_SERVICE;
}

export async function setGenericPassword(
  username: string,
  password: string,
  options?: { service?: string; accessible?: string }
): Promise<{ service: string; storage: string } | false> {
  const service = serviceKey(options);
  const store = await loadStore();
  store[service] = { username, password, service };
  await persistStore(store);
  return { service, storage: 'file' };
}

export async function getGenericPassword(
  options?: { service?: string }
): Promise<StoredEntry | false> {
  const service = serviceKey(options);
  const store = await loadStore();
  const entry = store[service];
  if (!entry) return false;
  return { ...entry };
}

export async function resetGenericPassword(
  options?: { service?: string }
): Promise<boolean> {
  const service = serviceKey(options);
  const store = await loadStore();
  if (!(service in store)) return false;
  delete store[service];
  await persistStore(store);
  return true;
}
