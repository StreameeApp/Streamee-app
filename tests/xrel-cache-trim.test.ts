import assert from 'node:assert/strict';
import { test } from 'node:test';

const { trimXrelCacheEntries } = await import('../src/renderer/services/xrel.ts?cache-trim-test');

type Entry = Parameters<typeof trimXrelCacheEntries>[0][number] & { id: string };

const DAY = 24 * 60 * 60 * 1000;
const now = Date.UTC(2026, 11, 6, 12, 0, 0);

function entry(id: string, overrides: Partial<Entry> = {}): Entry {
  return {
    id,
    provider: 'xrel',
    lookupTier: 'feed',
    verifiedAt: now,
    updatedAt: now,
    rank: 60,
    mediaType: 'movie',
    xrelId: id,
    imdbId: undefined,
    language: 'english',
    ...overrides,
  } as Entry;
}

test('cache trim keeps title lookups with old release dates when the feed is full', () => {
  const feed = Array.from({ length: 20 }, (_, index) => entry(`feed-${index}`, {
    updatedAt: now - index * 60_000,
  }));
  const oldSrrdbHit = entry('srrdb-old', {
    provider: 'srrdb',
    lookupTier: 'background',
    imdbId: 'tt0000001',
    updatedAt: now - 5 * 365 * DAY,
    verifiedAt: now - 60_000,
  });
  const oldAddonHit = entry('addon-old', {
    provider: 'addon',
    lookupTier: 'background',
    imdbId: 'tt0000002',
    updatedAt: now - 30 * DAY,
    verifiedAt: now - 30 * DAY,
  });

  const kept = trimXrelCacheEntries([...feed, oldSrrdbHit, oldAddonHit], now, {
    maxEntries: 10,
    maxLookupEntries: 4,
    maxLookupTitles: 4,
  });

  assert.equal(kept.length, 10);
  assert.ok(kept.includes(oldSrrdbHit));
  assert.ok(kept.includes(oldAddonHit));
  assert.deepEqual(
    kept.filter((item) => item.lookupTier === 'feed').map((item) => item.id),
    feed.slice(0, 8).map((item) => item.id),
  );
});

test('cache trim keeps the best entry of each looked-up title before extra episodes', () => {
  const longSeries = Array.from({ length: 30 }, (_, index) => entry(`series-e${index}`, {
    provider: 'srrdb',
    lookupTier: 'background',
    mediaType: 'series',
    imdbId: 'tt0000010',
    rank: index === 3 ? 96 : 60,
    verifiedAt: now,
  }));
  const otherTitles = Array.from({ length: 5 }, (_, index) => entry(`movie-${index}`, {
    provider: 'srrdb',
    lookupTier: 'precise',
    imdbId: `tt100000${index}`,
    verifiedAt: now - (index + 1) * DAY,
  }));

  const kept = trimXrelCacheEntries([...longSeries, ...otherTitles], now, {
    maxEntries: 10,
    maxLookupEntries: 10,
    maxLookupTitles: 6,
  });

  assert.equal(kept.length, 10);
  for (const title of otherTitles) assert.ok(kept.includes(title), title.id);
  assert.ok(kept.some((item) => item.id === 'series-e3'), 'the best series release stays');
});

test('cache trim keeps a feed release that a title lookup confirmed', () => {
  const feed = Array.from({ length: 12 }, (_, index) => entry(`feed-${index}`, {
    updatedAt: now - index * 60_000,
  }));
  const confirmed = entry('confirmed', {
    updatedAt: now - 400 * DAY,
    lookedUpAt: now - DAY,
  });

  const kept = trimXrelCacheEntries([...feed, confirmed], now, {
    maxEntries: 6,
    maxLookupEntries: 2,
    maxLookupTitles: 2,
  });

  assert.ok(kept.includes(confirmed));
  assert.equal(kept.length, 6);
});

test('cache trim changes nothing below the limit', () => {
  const entries = [entry('a'), entry('b')];
  assert.equal(trimXrelCacheEntries(entries, now, { maxEntries: 5 }), entries);
});
