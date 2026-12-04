import { getImdbDatasetSnapshot, getLocalImdbRating, initializeImdbDataset } from './imdb-dataset.ts';
import { canFetchOmdbRatings, getOmdbRatingDetails } from './omdb.ts';
import type { ImdbRatingDetails } from './rating-policy.ts';
import { resolveTmdbImdbId } from './tmdb-identity.ts';

export async function canFetchImdbRatings(): Promise<boolean> {
  await initializeImdbDataset();
  const dataset = getImdbDatasetSnapshot();
  return (dataset.enabled && dataset.ready) || await canFetchOmdbRatings();
}

export async function getImdbRatingDetails(imdbId: string): Promise<ImdbRatingDetails | null> {
  return await getLocalImdbRating(imdbId) ?? await getOmdbRatingDetails(imdbId);
}

export function isLocalImdbDatasetReady(): boolean {
  const dataset = getImdbDatasetSnapshot();
  return dataset.enabled && dataset.ready;
}

interface ImdbRatedItem {
  id: string;
  type: 'movie' | 'series';
  imdbId?: string;
  imdbRating?: number;
  imdbVotes?: number;
}

/**
 * Adds IMDb scores from the local dataset only. OMDb is not used here because a
 * Discover filter can request many titles and would use the daily OMDb limit.
 */
export async function attachLocalImdbRatings<T extends ImdbRatedItem>(items: T[]): Promise<T[]> {
  await initializeImdbDataset();
  if (!isLocalImdbDatasetReady()) return items;
  return Promise.all(items.map(async (item) => {
    try {
      const imdbId = await resolveTmdbImdbId(item);
      if (!imdbId) return item;
      const rating = await getLocalImdbRating(imdbId);
      return rating
        ? { ...item, imdbId, imdbRating: rating.rating, imdbVotes: rating.votes }
        : { ...item, imdbId };
    } catch {
      // A title without a known IMDb identity keeps its TMDB data.
      return item;
    }
  }));
}
