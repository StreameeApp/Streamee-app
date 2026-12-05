import { useEffect, useRef, useState } from 'react';
import type { MetaPreview } from '../store';
import { OMDB_SETTINGS_CHANGED_EVENT } from '../services/omdb';
import { IMDB_DATASET_RATINGS_CHANGED_EVENT } from '../services/imdb-dataset';
import { canFetchImdbRatings, getImdbRatingDetails } from '../services/imdb-ratings';
import { formatRatingVotes, getDisplayRating, isValidRating, ratingDescription, type ImdbRatingDetails, type RatingItem } from '../services/rating-policy';
import { resolveTmdbImdbId } from '../services/tmdb-identity';
import './RatingBadge.css';

// Starts the lookup for badges in the next screen below (and a part of a screen above),
// so the score is ready when the badge scrolls into view. A percentage is relative
// to the height of the scroll container.
const PRELOAD_MARGIN = '25% 0px 100% 0px';
const MAX_REMEMBERED_RATINGS = 2_000;

// Scores that this session loaded. A badge that mounts again (for example after
// a page change) shows its score at once, without a new lookup. Only found scores
// are kept: the lookup also returns null when the service is temporarily
// unavailable, and that result must not stop a later retry.
const rememberedRatings = new Map<string, ImdbRatingDetails>();
// Changes when the settings change, so that a lookup that started with the old
// settings cannot put its result back after the clear.
let rememberedRatingsGeneration = 0;

/**
 * Finds the element that scrolls the badge. The lists scroll inside `.main-content`,
 * not the window, and that element clips badges below the visible area. An observer
 * on the window therefore never saw them before they were visible.
 */
function findScrollContainer(element: HTMLElement): HTMLElement | null {
  for (let parent = element.parentElement; parent; parent = parent.parentElement) {
    const { overflowY } = window.getComputedStyle(parent);
    if (overflowY === 'auto' || overflowY === 'scroll' || overflowY === 'overlay') return parent;
  }
  return null;
}

function rememberRating(key: string, rating: ImdbRatingDetails | null, generation: number): void {
  if (!rating || generation !== rememberedRatingsGeneration) return;
  rememberedRatings.delete(key);
  rememberedRatings.set(key, rating);
  while (rememberedRatings.size > MAX_REMEMBERED_RATINGS) {
    rememberedRatings.delete(rememberedRatings.keys().next().value!);
  }
}

if (typeof window !== 'undefined') {
  const forgetRatings = () => {
    rememberedRatingsGeneration += 1;
    rememberedRatings.clear();
  };
  window.addEventListener(OMDB_SETTINGS_CHANGED_EVENT, forgetRatings);
  window.addEventListener(IMDB_DATASET_RATINGS_CHANGED_EVENT, forgetRatings);
}

interface RatingBadgeProps {
  item: Pick<MetaPreview, 'id' | 'type' | 'imdbId'> & RatingItem;
  variant?: 'poster' | 'inline';
}

export default function RatingBadge({ item, variant = 'poster' }: RatingBadgeProps) {
  const elementRef = useRef<HTMLSpanElement>(null);
  const [settingsVersion, setSettingsVersion] = useState(0);
  const [loaded, setLoaded] = useState<{ key: string; version: number; rating: ImdbRatingDetails | null } | null>(null);
  const explicitImdbId = item.imdbId || (/^tt\d+$/i.test(item.id) ? item.id : undefined);
  const key = `${item.type}:${item.id}:${explicitImdbId ?? ''}`;
  // A list that already attached a local IMDb score (score and votes) needs no second lookup.
  const hasAttachedImdbRating = isValidRating(item.imdbRating)
    && Number.isSafeInteger(item.imdbVotes) && item.imdbVotes! > 0;

  useEffect(() => {
    const onSettingsChanged = () => setSettingsVersion((version) => version + 1);
    window.addEventListener(OMDB_SETTINGS_CHANGED_EVENT, onSettingsChanged);
    window.addEventListener(IMDB_DATASET_RATINGS_CHANGED_EVENT, onSettingsChanged);
    return () => {
      window.removeEventListener(OMDB_SETTINGS_CHANGED_EVENT, onSettingsChanged);
      window.removeEventListener(IMDB_DATASET_RATINGS_CHANGED_EVENT, onSettingsChanged);
    };
  }, []);

  useEffect(() => {
    if (hasAttachedImdbRating || rememberedRatings.has(key)) return undefined;
    let cancelled = false;
    let started = false;
    const loadRating = async () => {
      if (started || cancelled) return;
      started = true;
      const generation = rememberedRatingsGeneration;
      try {
        // An explicit IMDb ID can still use its saved score without a configured key.
        if (!explicitImdbId && !(await canFetchImdbRatings())) return;
        if (cancelled) return;
        const imdbId = await resolveTmdbImdbId({ id: item.id, type: item.type, imdbId: explicitImdbId });
        if (!imdbId || cancelled) return;
        const rating = await getImdbRatingDetails(imdbId);
        rememberRating(key, rating, generation);
        if (!cancelled) setLoaded({ key, version: settingsVersion, rating });
      } catch {
        // A missing identity or unavailable service leaves the metadata score visible.
      }
    };
    const element = elementRef.current;
    const observer = element && typeof IntersectionObserver !== 'undefined'
      ? new IntersectionObserver((entries) => {
          if (!entries.some((entry) => entry.isIntersecting)) return;
          observer?.disconnect();
          void loadRating();
        }, { root: findScrollContainer(element), rootMargin: PRELOAD_MARGIN })
      : null;
    if (observer && element) observer.observe(element);
    else void loadRating();
    return () => {
      cancelled = true;
      observer?.disconnect();
    };
  }, [key, item.id, item.type, explicitImdbId, settingsVersion, hasAttachedImdbRating]);

  const loadedRating = loaded?.key === key && loaded.version === settingsVersion ? loaded.rating : undefined;
  const rating = getDisplayRating(item, loadedRating ?? rememberedRatings.get(key) ?? null);
  const description = rating ? ratingDescription(rating) : undefined;
  return (
    <span
      ref={elementRef}
      className={`media-rating media-rating--${variant}${rating ? ` media-rating--${rating.source}` : ' media-rating--empty'}`}
      title={description}
      aria-label={description}
      aria-hidden={!rating || undefined}
    >
      {rating && <>
        <span className="media-rating-score">
          <span className="media-rating-source">{rating.source === 'imdb' ? 'IMDb' : rating.source === 'trakt' ? 'Trakt' : 'TMDB'}</span>
          <strong>{rating.rating.toFixed(1)}</strong>
        </span>
        {rating.votes !== undefined && <span className="media-rating-votes">{formatRatingVotes(rating.votes)} votes</span>}
      </>}
    </span>
  );
}
