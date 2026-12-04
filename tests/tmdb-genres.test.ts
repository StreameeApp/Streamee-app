import assert from 'node:assert/strict';
import test from 'node:test';
import {
  TMDB_COMBINED_GENRES,
  TMDB_GENRES,
  convertGenreForFilter,
  getGenreOptions,
  resolveDiscoverGenreIds,
} from '../src/renderer/services/tmdb-genres.ts';

test('combined genres have unique ids that point at real movie and TV genres', () => {
  const ids = TMDB_COMBINED_GENRES.map((genre) => genre.id);
  assert.equal(new Set(ids).size, ids.length);
  const movieIds = new Set(TMDB_GENRES.movie.map((genre) => genre.id));
  const tvIds = new Set(TMDB_GENRES.tv.map((genre) => genre.id));
  for (const genre of TMDB_COMBINED_GENRES) {
    assert.ok(genre.movieId !== undefined || genre.tvId !== undefined, genre.name);
    if (genre.movieId !== undefined) assert.ok(movieIds.has(genre.movieId), genre.name);
    if (genre.tvId !== undefined) assert.ok(tvIds.has(genre.tvId), genre.name);
    assert.equal(genre.id, genre.movieId ?? genre.tvId, genre.name);
  }
  // Every movie and TV genre can be reached from the All list.
  for (const genre of TMDB_GENRES.movie) {
    assert.ok(TMDB_COMBINED_GENRES.some((combined) => combined.movieId === genre.id), genre.name);
  }
  for (const genre of TMDB_GENRES.tv) {
    assert.ok(TMDB_COMBINED_GENRES.some((combined) => combined.tvId === genre.id), genre.name);
  }
});

test('All sends each side its own genre id and skips a side without the genre', () => {
  assert.deepEqual(resolveDiscoverGenreIds(null, 'all'), { movie: null, tv: null });
  assert.deepEqual(resolveDiscoverGenreIds(28, 'all'), { movie: 28, tv: 10759 });
  assert.deepEqual(resolveDiscoverGenreIds(878, 'all'), { movie: 878, tv: 10765 });
  assert.deepEqual(resolveDiscoverGenreIds(27, 'all'), { movie: 27, tv: undefined });
  assert.deepEqual(resolveDiscoverGenreIds(10764, 'all'), { movie: undefined, tv: 10764 });
  assert.deepEqual(resolveDiscoverGenreIds(35, 'movie'), { movie: 35, tv: undefined });
  assert.deepEqual(resolveDiscoverGenreIds(10759, 'tv'), { movie: undefined, tv: 10759 });
  assert.deepEqual(resolveDiscoverGenreIds(999999, 'all'), { movie: undefined, tv: undefined });
});

test('a genre follows the closest match when the media filter changes', () => {
  assert.equal(convertGenreForFilter(28, 'movie', 'tv'), 10759);
  assert.equal(convertGenreForFilter(10759, 'tv', 'movie'), 28);
  assert.equal(convertGenreForFilter(10765, 'tv', 'all'), 14);
  assert.equal(convertGenreForFilter(878, 'all', 'tv'), 10765);
  assert.equal(convertGenreForFilter(27, 'all', 'tv'), null);
  assert.equal(convertGenreForFilter(10762, 'tv', 'movie'), null);
  assert.equal(convertGenreForFilter(35, 'all', 'all'), 35);
  assert.equal(convertGenreForFilter(null, 'movie', 'tv'), null);
});

test('each media filter offers its own genre list', () => {
  assert.equal(getGenreOptions('movie'), TMDB_GENRES.movie);
  assert.equal(getGenreOptions('tv'), TMDB_GENRES.tv);
  assert.equal(getGenreOptions('all'), TMDB_COMBINED_GENRES);
});
