/**
 * Trakt accepts only TMDB identities here. Add-on items use their own prefix
 * (for example "provider:123"), and that number is not a TMDB number: sending
 * it can fail on every sync, or mark a different title as watched.
 */
const TMDB_META_ID = /^(?:movie|tv):(\d+)$/;
const TMDB_EPISODE_KEY = /^\d+:\d+:\d+$/;

/** The TMDB number of a "movie:<id>" or "tv:<id>" meta id, otherwise NaN. */
export function parseTmdbId(metaId: string): number {
  const match = TMDB_META_ID.exec(metaId);
  return match ? Number(match[1]) : Number.NaN;
}

export function isTmdbMetaId(metaId: string): boolean {
  return TMDB_META_ID.test(metaId);
}

/** True for "<tmdb>:<season>:<episode>"; add-on episode keys keep their prefix. */
export function isTmdbEpisodeKey(key: string): boolean {
  return TMDB_EPISODE_KEY.test(key);
}
