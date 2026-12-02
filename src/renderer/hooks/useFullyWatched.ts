import { useCallback, useMemo } from 'react';
import { useStore, type MetaPreview } from '../store';

type WatchedMeta = Pick<MetaPreview, 'id' | 'type'>;

/**
 * Id used as the prefix of `watchedEpisodes` keys for a series.
 * TMDB series (`tv:<tmdbId>`) use the bare TMDB id; add-on series use their full meta id.
 */
export function getSeriesWatchId(meta: Pick<MetaPreview, 'id'>): string {
  return meta.id.startsWith('tv:') ? meta.id.slice(3) : meta.id;
}

/** Counts watched regular (season >= 1) episodes per series watch id. */
export function buildWatchedEpisodeCounts(watchedEpisodes: Record<string, string | boolean>): Map<string, number> {
  const counts = new Map<string, number>();
  for (const [key, value] of Object.entries(watchedEpisodes)) {
    if (!value) continue;
    // Keys are `${watchId}:${season}:${episode}`; add-on watch ids may contain colons.
    const episodeSep = key.lastIndexOf(':');
    const seasonSep = episodeSep > 0 ? key.lastIndexOf(':', episodeSep - 1) : -1;
    if (seasonSep <= 0) continue;
    const season = Number(key.slice(seasonSep + 1, episodeSep));
    if (!Number.isFinite(season) || season < 1) continue;
    const watchId = key.slice(0, seasonSep);
    counts.set(watchId, (counts.get(watchId) ?? 0) + 1);
  }
  return counts;
}

/**
 * Single greyout rule for posters:
 * - movies: watched when they are in the watched list
 * - TMDB series: watched only when every aired regular episode is watched
 *   (unknown aired count means not yet greyed out)
 * - add-on series without an aired count: watched when in the watched list
 */
export function isMetaFullyWatched(
  meta: WatchedMeta,
  watchedIds: Set<string>,
  watchedEpisodeCounts: Map<string, number>,
  airedEpisodeCounts: Record<string, number>
): boolean {
  if (meta.type !== 'series') {
    return watchedIds.has(meta.id);
  }
  const watchId = getSeriesWatchId(meta);
  const aired = airedEpisodeCounts[watchId];
  if (typeof aired !== 'number' || aired <= 0) {
    // Add-on series have no TMDB aired count; fall back to explicit show-level history.
    return !/^\d+$/.test(watchId) && watchedIds.has(meta.id);
  }
  return (watchedEpisodeCounts.get(watchId) ?? 0) >= aired;
}

/** Returns a memoized `(meta) => boolean` implementing the shared greyout rule. */
export function useFullyWatched(): (meta: WatchedMeta) => boolean {
  const watched = useStore((state) => state.watched);
  const watchedEpisodes = useStore((state) => state.watchedEpisodes);
  const airedEpisodeCounts = useStore((state) => state.seriesAiredEpisodeCounts);

  const watchedIds = useMemo(() => new Set(watched.map((item) => item.id)), [watched]);
  const watchedEpisodeCounts = useMemo(() => buildWatchedEpisodeCounts(watchedEpisodes), [watchedEpisodes]);

  return useCallback(
    (meta: WatchedMeta) => isMetaFullyWatched(meta, watchedIds, watchedEpisodeCounts, airedEpisodeCounts),
    [airedEpisodeCounts, watchedEpisodeCounts, watchedIds]
  );
}
