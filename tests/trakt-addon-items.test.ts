import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { rolldown } from 'rolldown';
import { isTmdbEpisodeKey, isTmdbMetaId, parseTmdbId } from '../src/renderer/services/trakt-ids.ts';

const syncPath = fileURLToPath(new URL('../src/renderer/services/trakt-sync.ts', import.meta.url));

// Bundles the real sync module with a stand-in Trakt client, TMDB client and store.
const stubs: Record<string, string> = {
  '../services/trakt': `
    const t = globalThis.__trakt;
    const ok = (data) => async () => ({ data: typeof data === 'function' ? data() : data, success: true });
    const none = async () => true;
    const batch = (name) => async (payload) => { t.calls.push([name, structuredClone(payload)]); return true; };
    export const ensureValidToken = async () => 'token';
    export const isAuthenticated = () => true;
    export const getWatchedShowsResult = ok(() => t.shows);
    export const getWatchedMoviesResult = ok(() => t.movies);
    export const getWatchlistResult = ok(() => t.watchlist);
    export const getPlaybackProgressResult = ok([]);
    export const getWatchHistoryResult = async () => ({ data: [], success: true, hasMore: false });
    export const getLastActivities = async () => ({
      all: '2026-12-01T00:00:00Z',
      movies: { watched_at: '2026-12-01T00:00:00Z', watchlisted_at: '2026-12-01T00:00:00Z' },
      episodes: { watched_at: '2026-12-01T00:00:00Z' },
      shows: { watchlisted_at: '2026-12-01T00:00:00Z' },
      watchlist: { updated_at: '2026-12-01T00:00:00Z' },
    });
    const single = (name) => async (...args) => { t.calls.push([name, args]); return true; };
    export const addToWatchlist = single('single');
    export const removeFromWatchlist = single('single');
    export const markAsWatched = single('single');
    export const removeFromHistory = single('single');
    export const markSeasonAsWatched = none;
    export const addHistoryBatch = batch('addHistory');
    export const removeHistoryBatch = batch('removeHistory');
    export const addWatchlistBatch = batch('addWatchlist');
    export const removeWatchlistBatch = batch('removeWatchlist');
    export const getTraktRateLimitRetryAt = () => null;
    export const getTraktErrorDiagnostics = (error) => String(error);
    export const getTraktSyncNotFound = () => new Set();
    export const isTraktRateLimitError = () => false;
  `,
  '../services/tmdb': 'export const enrichTmdbItemsById = async () => [];',
  '../store': 'export const useStore = { getState: () => globalThis.__store };',
};

async function loadSync(): Promise<typeof import('../src/renderer/services/trakt-sync.ts')> {
  const bundle = await rolldown({
    input: syncPath,
    plugins: [{
      name: 'stubs',
      resolveId: (id: string) => (id in stubs ? `\0${id}` : null),
      load: (id: string) => (id.startsWith('\0') && id.slice(1) in stubs ? stubs[id.slice(1)] : null),
    }],
  });
  const { output } = await bundle.generate({ format: 'esm' });
  return import(`data:text/javascript;base64,${Buffer.from(output[0].code).toString('base64')}`);
}

test('only TMDB identities are Trakt identities', () => {
  assert.equal(parseTmdbId('movie:603'), 603);
  assert.equal(parseTmdbId('tv:1399'), 1399);
  for (const id of ['provider:1234567', 'series:12', 'movie:12abc', 'movie:', 'tt0133093', 'movie:1:2']) {
    assert.ok(Number.isNaN(parseTmdbId(id)), id);
    assert.equal(isTmdbMetaId(id), false, id);
  }
  assert.equal(isTmdbEpisodeKey('1399:1:2'), true);
  assert.equal(isTmdbEpisodeKey('provider:9:1:2'), false);
});

test('an add-on item cannot block Trakt sync, reach Trakt, or be removed by a pull', async () => {
  const saved = new Map<string, string>();
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: {
      getItem: (key: string) => saved.get(key) ?? null,
      setItem: (key: string, value: string) => saved.set(key, value),
      removeItem: (key: string) => saved.delete(key),
    },
  });
  const listedAt = '2026-11-01T00:00:00Z';
  const calls: Array<[string, any]> = [];
  Object.assign(globalThis, {
    __trakt: {
      calls,
      shows: [],
      movies: [{ movie: { title: 'Known', ids: { tmdb: 603 } } }],
      watchlist: [{ type: 'movie', listed_at: listedAt, movie: { title: 'Listed', ids: { tmdb: 700 } } }],
    },
  });
  const state: any = {
    watched: [
      { id: 'movie:603', type: 'movie', name: 'Known' },
      { id: 'provider:1234567', type: 'movie', name: 'Add-on item' },
    ],
    watchlist: [
      { id: 'movie:700', type: 'movie', name: 'Listed', listedAt },
      { id: 'provider:55', type: 'movie', name: 'Add-on listed', listedAt },
      { id: 'movie:701', type: 'movie', name: 'Deleted on Trakt', listedAt },
    ],
    watchedEpisodes: { 'provider:9:1:2': true },
    continueWatching: [],
    pendingTraktHistory: [],
    pendingTraktWatchlist: [],
    traktLastSync: 1,
    setWatched: (value: any) => { state.watched = value; },
    setWatchlist: (value: any) => { state.watchlist = value; },
    setWatchedEpisodes: (value: any) => { state.watchedEpisodes = value; },
    setContinueWatching: (value: any) => { state.continueWatching = value; },
    setTraktLastSync: (value: number) => { state.traktLastSync = value; },
    removeFromWatchlist: (id: string) => {
      state.watchlist = state.watchlist.filter((item: any) => item.id !== id);
    },
    queuePendingTraktHistory: (action: any) => state.pendingTraktHistory.push(action),
    queuePendingTraktWatchlist: (action: any) => state.pendingTraktWatchlist.push(action),
    removePendingTraktHistory: () => { state.pendingTraktHistory = []; },
    removePendingTraktWatchlist: () => { state.pendingTraktWatchlist = []; },
  };
  Object.assign(globalThis, { __store: state });
  const sync = await loadSync();

  // movie:701 is not on Trakt yet, so exactly that item is pushed.
  (globalThis as any).__trakt.watchlist.push({ type: 'movie', listed_at: listedAt, movie: { title: 'x', ids: { tmdb: 701 } } });
  const pushed = await sync.syncToTrakt();
  assert.equal(pushed.success, true, JSON.stringify(pushed));
  assert.doesNotMatch(JSON.stringify(calls), /1234567|"tmdb":55\b|"tmdb":9\b/);

  assert.equal(await sync.pushWatchedToTrakt({ id: 'provider:1', type: 'movie', name: 'x' } as any), true);
  assert.equal(await sync.pushWatchlistToTrakt({ id: 'provider:1', type: 'movie', name: 'x' } as any, 'add'), true);
  assert.equal(calls.some(([name]) => name === 'single'), false, 'an add-on item must not reach Trakt');
  assert.equal(state.pendingTraktHistory.length + state.pendingTraktWatchlist.length, 0);

  // Now movie:701 was deleted on Trakt: the pull removes it, but no add-on item.
  (globalThis as any).__trakt.watchlist.pop();
  const pulled = await sync.syncFromTrakt(undefined, { fullHistory: false });
  assert.equal(pulled.success, true, JSON.stringify(pulled));
  assert.deepEqual(state.watchlist.map((item: any) => item.id).sort(), ['movie:700', 'provider:55']);
  assert.ok(state.watched.some((item: any) => item.id === 'provider:1234567'));
  assert.equal(state.watchedEpisodes['provider:9:1:2'], true);
});
