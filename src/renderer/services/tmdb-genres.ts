export interface TmdbGenre {
  id: number;
  name: string;
}

export type TmdbGenreFilter = 'all' | 'movie' | 'tv';

export const TMDB_GENRES: { movie: TmdbGenre[]; tv: TmdbGenre[] } = {
  movie: [
    { id: 28, name: 'Action' },
    { id: 12, name: 'Adventure' },
    { id: 16, name: 'Animation' },
    { id: 35, name: 'Comedy' },
    { id: 80, name: 'Crime' },
    { id: 99, name: 'Documentary' },
    { id: 18, name: 'Drama' },
    { id: 10751, name: 'Family' },
    { id: 14, name: 'Fantasy' },
    { id: 36, name: 'History' },
    { id: 27, name: 'Horror' },
    { id: 10402, name: 'Music' },
    { id: 9648, name: 'Mystery' },
    { id: 10749, name: 'Romance' },
    { id: 878, name: 'Science Fiction' },
    { id: 10770, name: 'TV Movie' },
    { id: 53, name: 'Thriller' },
    { id: 10752, name: 'War' },
    { id: 37, name: 'Western' }
  ],
  tv: [
    { id: 10759, name: 'Action & Adventure' },
    { id: 16, name: 'Animation' },
    { id: 35, name: 'Comedy' },
    { id: 80, name: 'Crime' },
    { id: 99, name: 'Documentary' },
    { id: 18, name: 'Drama' },
    { id: 10751, name: 'Family' },
    { id: 10762, name: 'Kids' },
    { id: 9648, name: 'Mystery' },
    { id: 10763, name: 'News' },
    { id: 10764, name: 'Reality' },
    { id: 10765, name: 'Sci-Fi & Fantasy' },
    { id: 10766, name: 'Soap' },
    { id: 10767, name: 'Talk' },
    { id: 10768, name: 'War & Politics' },
    { id: 37, name: 'Western' }
  ]
};

export interface TmdbCombinedGenre extends TmdbGenre {
  movieId?: number;
  tvId?: number;
}

/**
 * TMDB keeps separate movie and TV genre lists. A combined genre maps one name
 * to the closest genre in each list. Its id is the movie genre id when one exists,
 * else the TV genre id, so every combined id is unique.
 */
export const TMDB_COMBINED_GENRES: TmdbCombinedGenre[] = [
  { id: 28, name: 'Action', movieId: 28, tvId: 10759 },
  { id: 12, name: 'Adventure', movieId: 12, tvId: 10759 },
  { id: 16, name: 'Animation', movieId: 16, tvId: 16 },
  { id: 35, name: 'Comedy', movieId: 35, tvId: 35 },
  { id: 80, name: 'Crime', movieId: 80, tvId: 80 },
  { id: 99, name: 'Documentary', movieId: 99, tvId: 99 },
  { id: 18, name: 'Drama', movieId: 18, tvId: 18 },
  { id: 10751, name: 'Family', movieId: 10751, tvId: 10751 },
  { id: 14, name: 'Fantasy', movieId: 14, tvId: 10765 },
  { id: 36, name: 'History (Movies)', movieId: 36 },
  { id: 27, name: 'Horror (Movies)', movieId: 27 },
  { id: 10762, name: 'Kids (TV)', tvId: 10762 },
  { id: 10402, name: 'Music (Movies)', movieId: 10402 },
  { id: 9648, name: 'Mystery', movieId: 9648, tvId: 9648 },
  { id: 10763, name: 'News (TV)', tvId: 10763 },
  { id: 10764, name: 'Reality (TV)', tvId: 10764 },
  { id: 10749, name: 'Romance (Movies)', movieId: 10749 },
  { id: 878, name: 'Science Fiction', movieId: 878, tvId: 10765 },
  { id: 10766, name: 'Soap (TV)', tvId: 10766 },
  { id: 10767, name: 'Talk (TV)', tvId: 10767 },
  { id: 53, name: 'Thriller (Movies)', movieId: 53 },
  { id: 10770, name: 'TV Movie (Movies)', movieId: 10770 },
  { id: 10752, name: 'War', movieId: 10752, tvId: 10768 },
  { id: 37, name: 'Western', movieId: 37, tvId: 37 },
];

export function getGenreOptions(filter: TmdbGenreFilter): TmdbGenre[] {
  if (filter === 'movie') return TMDB_GENRES.movie;
  if (filter === 'tv') return TMDB_GENRES.tv;
  return TMDB_COMBINED_GENRES;
}

function findCombinedGenre(genreId: number, filter: TmdbGenreFilter): TmdbCombinedGenre | undefined {
  if (filter === 'all') return TMDB_COMBINED_GENRES.find((genre) => genre.id === genreId);
  const key = filter === 'movie' ? 'movieId' : 'tvId';
  return TMDB_COMBINED_GENRES.find((genre) => genre[key] === genreId);
}

/**
 * Gives the genre id to send to each TMDB discover request. A side is null when
 * no genre is selected, and undefined when the genre does not exist on that side,
 * so that side must be skipped.
 */
export function resolveDiscoverGenreIds(
  genreId: number | null | undefined,
  filter: TmdbGenreFilter,
): { movie: number | null | undefined; tv: number | null | undefined } {
  if (genreId === null || genreId === undefined) return { movie: null, tv: null };
  if (filter === 'movie') return { movie: genreId, tv: undefined };
  if (filter === 'tv') return { movie: undefined, tv: genreId };
  const genre = findCombinedGenre(genreId, 'all');
  if (!genre) return { movie: undefined, tv: undefined };
  return { movie: genre.movieId, tv: genre.tvId };
}

/** Keeps the closest genre when the Movies, TV or All filter changes. */
export function convertGenreForFilter(
  genreId: number | null,
  from: TmdbGenreFilter,
  to: TmdbGenreFilter,
): number | null {
  if (genreId === null || from === to) return genreId;
  const genre = findCombinedGenre(genreId, from);
  if (!genre) return null;
  if (to === 'all') return genre.id;
  return (to === 'movie' ? genre.movieId : genre.tvId) ?? null;
}
