import { useStore } from '../store';
import { buildWatchedEpisodeCounts, getSeriesWatchId } from '../hooks/useFullyWatched';
import { getTmdbSeriesSchedule, isTmdbConfigured } from './tmdb';

const FETCH_CONCURRENCY = 4;
// Background refreshes re-check a show at most this often per session (TMDB data is cached for a day).
const RECHECK_AFTER_MS = 6 * 60 * 60 * 1000;
const RETRY_AFTER_FAILURE_MS = 10 * 60 * 1000;

const nextCheckAt = new Map<string, number>();

let activeRefresh: Promise<void> | null = null;
let rerunRequested = false;

function isTmdbWatchId(watchId: string): boolean {
  return /^\d+$/.test(watchId);
}

/**
 * TMDB series whose aired count is missing, or which currently look fully watched.
 * Aired counts only grow, so a show that is not fully watched cannot become fully
 * watched through a count refresh; only those two groups need fetching.
 */
function collectRefreshTargets(onlyWatchIds?: string[]): string[] {
  const { watched, watchedEpisodes, seriesAiredEpisodeCounts } = useStore.getState();
  const watchedCounts = buildWatchedEpisodeCounts(watchedEpisodes);

  const candidates = new Set<string>(onlyWatchIds ?? []);
  if (!onlyWatchIds) {
    watchedCounts.forEach((_count, watchId) => candidates.add(watchId));
    watched
      .filter((item) => item.type === 'series')
      .forEach((item) => candidates.add(getSeriesWatchId(item)));
  }

  const now = Date.now();
  return [...candidates].filter((watchId) => {
    if (!isTmdbWatchId(watchId)) return false;
    if (onlyWatchIds) return true;
    if ((nextCheckAt.get(watchId) ?? 0) > now) return false;
    const aired = seriesAiredEpisodeCounts[watchId];
    if (typeof aired !== 'number') return true;
    return (watchedCounts.get(watchId) ?? 0) >= aired;
  });
}

async function fetchAiredCounts(watchIds: string[]): Promise<void> {
  const queue = [...watchIds];
  const worker = async () => {
    while (queue.length > 0) {
      const watchId = queue.shift();
      if (!watchId) continue;
      try {
        // Persistently cached for a day, so repeat runs are cheap.
        const schedule = await getTmdbSeriesSchedule(Number(watchId), { throwOnError: true });
        if (typeof schedule.airedEpisodeCount === 'number') {
          useStore.getState().setSeriesAiredEpisodeCounts({ [watchId]: schedule.airedEpisodeCount });
        }
        nextCheckAt.set(watchId, Date.now() + RECHECK_AFTER_MS);
      } catch (error) {
        nextCheckAt.set(watchId, Date.now() + RETRY_AFTER_FAILURE_MS);
        console.warn(`[AiredCounts] Could not load aired episodes for ${watchId}:`, error);
      }
    }
  };
  await Promise.all(Array.from({ length: Math.min(FETCH_CONCURRENCY, queue.length) }, worker));
}

/**
 * Fills `seriesAiredEpisodeCounts` used by the watched greyout rule.
 * Pass `watchIds` to force a refresh of specific shows (e.g. the open details page).
 */
export function refreshSeriesAiredEpisodeCounts(watchIds?: string[]): Promise<void> {
  if (!isTmdbConfigured()) return Promise.resolve();
  if (watchIds) {
    const targets = collectRefreshTargets(watchIds);
    return targets.length > 0 ? fetchAiredCounts(targets) : Promise.resolve();
  }
  if (activeRefresh) {
    rerunRequested = true;
    return activeRefresh;
  }
  activeRefresh = (async () => {
    do {
      rerunRequested = false;
      const targets = collectRefreshTargets();
      if (targets.length > 0) {
        await fetchAiredCounts(targets);
      }
    } while (rerunRequested);
  })().finally(() => {
    activeRefresh = null;
  });
  return activeRefresh;
}
