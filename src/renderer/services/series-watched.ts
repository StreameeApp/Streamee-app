import { useStore, type MetaPreview } from '../store';
import { getSeriesWatchId } from '../hooks/useFullyWatched';
import { getTmdbEpisodes, getTmdbSeriesSchedule } from './tmdb';
import { pushUnwatchedToTrakt, pushWatchedToTrakt } from './trakt-sync';

function isTmdbSeries(meta: Pick<MetaPreview, 'id' | 'type'>): boolean {
  return meta.type === 'series' && /^tv:\d+$/.test(meta.id);
}

function canSyncToTrakt(meta: Pick<MetaPreview, 'metadataSource'>): boolean {
  return useStore.getState().traktConnected && meta.metadataSource !== 'addon';
}

/**
 * Marks every aired regular episode of a TMDB series as watched and returns how many
 * episodes were marked. Uses the same "last aired episode" boundary as the aired count,
 * so a show marked this way meets the fully-watched greyout rule.
 */
async function markAiredEpisodesWatched(tmdbId: number, watchedAt: string): Promise<number> {
  const schedule = await getTmdbSeriesSchedule(tmdbId, { throwOnError: true });
  const last = schedule.lastAiredEpisode;
  if (!last) return 0;

  const store = useStore.getState();
  const watchId = String(tmdbId);
  let marked = 0;
  const seasons = schedule.seasons.filter((season) => season.season_number >= 1 && season.season_number <= last.season);
  for (const season of seasons) {
    const episodes = [...(await getTmdbEpisodes(tmdbId, season.season_number, { throwOnError: true }))]
      .sort((a, b) => a.episode_number - b.episode_number);
    // Positional cap mirrors the aired count (handles continuous numbering across seasons).
    const aired = season.season_number < last.season
      ? episodes
      : episodes.slice(0, Math.min(last.episode, season.episode_count || episodes.length));
    // Keep the original watch time of episodes that are already in history.
    const watchedEpisodes = useStore.getState().watchedEpisodes;
    const unwatched = aired
      .map((episode) => episode.episode_number)
      .filter((episode) => !watchedEpisodes[`${watchId}:${season.season_number}:${episode}`]);
    if (unwatched.length > 0) {
      store.markSeasonWatched(watchId, season.season_number, unwatched, watchedAt);
      marked += unwatched.length;
    }
  }
  if (typeof schedule.airedEpisodeCount === 'number') {
    store.setSeriesAiredEpisodeCounts({ [watchId]: schedule.airedEpisodeCount });
  }
  return marked;
}

/** Removes every watched episode of a series (TMDB or add-on). */
function clearSeriesEpisodes(meta: Pick<MetaPreview, 'id'>): void {
  const prefix = `${getSeriesWatchId(meta)}:`;
  const store = useStore.getState();
  const current = store.watchedEpisodes;
  if (!Object.keys(current).some((key) => key.startsWith(prefix))) return;
  const next: Record<string, string | boolean> = {};
  for (const [key, value] of Object.entries(current)) {
    if (!key.startsWith(prefix)) next[key] = value;
  }
  store.setWatchedEpisodes(next);
}

/**
 * Show-level "Mark as Watched": adds the title to watch history and, for TMDB series,
 * marks all aired episodes so the poster greyout and episode list agree.
 */
export async function markMetaWatched(meta: MetaPreview): Promise<void> {
  const watchedAt = meta.watchedAt ?? new Date().toISOString();
  const watchedMeta: MetaPreview = { ...meta, watchedAt };
  useStore.getState().addToWatched(watchedMeta);

  if (isTmdbSeries(meta)) {
    try {
      await markAiredEpisodesWatched(Number(getSeriesWatchId(meta)), watchedAt);
    } catch (error) {
      console.warn(`[Watched] Could not mark aired episodes for ${meta.id}:`, error);
    }
  }

  if (canSyncToTrakt(meta)) {
    await pushWatchedToTrakt(watchedMeta);
  }
}

/** Show-level "Mark as Unwatched": removes the title from history and clears its episodes. */
export async function markMetaUnwatched(meta: MetaPreview): Promise<void> {
  useStore.getState().removeFromWatched(meta.id);
  if (meta.type === 'series') {
    clearSeriesEpisodes(meta);
  }
  if (canSyncToTrakt(meta)) {
    await pushUnwatchedToTrakt(meta);
  }
}
