import assert from 'node:assert/strict';
import test from 'node:test';

const SNAPSHOT_KEY = 'sharedRendererStorageV1';
const START = Date.parse('2026-12-23T10:00:00Z');

class FakeStorage {
  map = new Map<string, string>();
  get length() { return this.map.size; }
  key(index: number) { return [...this.map.keys()][index] ?? null; }
  getItem(key: string) { return this.map.get(key) ?? null; }
  setItem(key: string, value: string) { this.map.set(key, String(value)); }
  removeItem(key: string) { this.map.delete(key); }
  clear() { this.map.clear(); }
}

let instance = 0;
/** Starts the module in a fresh "window", as an app start does. */
async function start(disk: { value: string | null }, local: Map<string, string>) {
  class Storage extends FakeStorage {}
  const localStorage = new Storage();
  localStorage.map = local;
  const writes: string[] = [];
  const listeners = new Map<string, () => void>();
  const invoke = async (command: string, args: { value: string }) => {
    if (command === 'get_setting') return disk.value;
    writes.push(args.value);
    disk.value = args.value;
    return null;
  };
  const window: any = {
    localStorage,
    location: { origin: 'http://tauri.localhost' },
    __TAURI_INTERNALS__: { invoke },
    setTimeout: (...args: Parameters<typeof setTimeout>) => setTimeout(...args),
    clearTimeout: (id: any) => clearTimeout(id),
    addEventListener: (name: string, listener: () => void) => listeners.set(name, listener),
  };
  for (const [name, value] of Object.entries({ window, localStorage, Storage })) {
    Object.defineProperty(globalThis, name, { configurable: true, writable: true, value });
  }
  const { initializeSharedRendererStorage } = await import(
    `../src/renderer/services/shared-storage.ts?instance=${instance++}`
  );
  await initializeSharedRendererStorage();
  return { localStorage, writes, close: () => listeners.get('pagehide')?.() };
}

const snapshot = (entries: Record<string, string>, updatedAt: number) =>
  JSON.stringify({ version: 1, updatedAt: new Date(updatedAt).toISOString(), entries });
const flush = async () => { for (let i = 0; i < 10; i += 1) await Promise.resolve(); };

test('frequent changes are combined and the last value is saved', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
  const disk = { value: snapshot({ 'streamee-storage': '0' }, START - 1000) };
  const app = await start(disk, new Map([['streamee-storage', '0']]));

  // Ten minutes of playback with one change every two seconds.
  for (let step = 1; step <= 300; step += 1) {
    app.localStorage.setItem('streamee-storage', String(step));
    t.mock.timers.tick(2_000);
    await flush();
  }
  assert.ok(app.writes.length >= 18 && app.writes.length <= 21, `${app.writes.length} writes`);
  t.mock.timers.tick(30_000);
  await flush();
  assert.equal(JSON.parse(disk.value).entries['streamee-storage'], '300');

  const count = app.writes.length;
  app.localStorage.setItem('streamee-storage', '300');
  t.mock.timers.tick(240_000);
  await flush();
  assert.equal(app.writes.length, count, 'an unchanged value is not written again');
});

test('a change after a quiet period is saved soon, and closing saves at once', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
  const disk = { value: snapshot({}, START - 1000) };
  const app = await start(disk, new Map());
  app.localStorage.setItem('streamee-settings', 'a');
  t.mock.timers.tick(1_000);
  await flush();
  assert.equal(JSON.parse(disk.value).entries['streamee-settings'], 'a');
  app.localStorage.setItem('streamee-settings', 'b');
  app.close();
  await flush();
  assert.equal(JSON.parse(disk.value).entries['streamee-settings'], 'b');
});

test('changes that were not saved before a crash survive the next start', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
  const disk = { value: snapshot({ 'streamee-storage': 'old' }, START - 1000) };
  const local = new Map([['streamee-storage', 'old']]);
  const app = await start(disk, local);
  app.localStorage.setItem('streamee-storage', 'new');
  // The process stops here: no timer and no pagehide.
  t.mock.timers.setTime(START + 500);
  const next = await start(disk, local);
  assert.equal(next.localStorage.getItem('streamee-storage'), 'new');
  assert.equal(JSON.parse(disk.value).entries['streamee-storage'], 'new');
});

test('a newer snapshot still replaces older or missing local data', async (t) => {
  t.mock.timers.enable({ apis: ['setTimeout', 'Date'], now: START });
  const disk = { value: snapshot({ 'streamee-storage': 'newer' }, START) };
  const older = new Map([
    ['streamee-storage', 'older'],
    ['shared-storage-changed-at-v1', new Date(START - 60_000).toISOString()],
  ]);
  assert.equal((await start(disk, older)).localStorage.getItem('streamee-storage'), 'newer');
  const lost = new Map([['shared-storage-changed-at-v1', new Date(START + 60_000).toISOString()]]);
  assert.equal((await start(disk, lost)).localStorage.getItem('streamee-storage'), 'newer');
});
