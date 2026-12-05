import type { IntroDbSegment, IntroDbSegments } from './tauri';

export type IntroDbSegmentType = 'intro' | 'recap' | 'outro';
export type IntroDbSkipMode = 'always-watch' | 'watch-once' | 'always-skip';

export interface IntroDbPlaybackSettings {
  introMode: IntroDbSkipMode;
  recapMode: IntroDbSkipMode;
  autoNextAtOutro: boolean;
  introSkipperEnabled: boolean;
}

export interface ValidatedIntroDbSegment extends IntroDbSegment {
  type: IntroDbSegmentType;
}

export const DEFAULT_INTRODB_PLAYBACK_SETTINGS: IntroDbPlaybackSettings = {
  introMode: 'always-watch',
  recapMode: 'always-watch',
  autoNextAtOutro: false,
  introSkipperEnabled: false,
};

const watchedOnceSegments = new Set<string>();

export function normalizeIntroDbSkipMode(value: unknown): IntroDbSkipMode {
  return value === 'watch-once' || value === 'always-skip' ? value : 'always-watch';
}

export function getIntroDbPlaybackSettings(): IntroDbPlaybackSettings {
  try {
    const stored = JSON.parse(localStorage.getItem('streamee-settings') || '{}') as Record<string, unknown>;
    return {
      introMode: normalizeIntroDbSkipMode(stored.introDbIntroMode),
      recapMode: normalizeIntroDbSkipMode(stored.introDbRecapMode),
      autoNextAtOutro: stored.introDbAutoNextAtOutro === true,
      introSkipperEnabled: stored.introSkipperEnabled === true,
    };
  } catch {
    return DEFAULT_INTRODB_PLAYBACK_SETTINGS;
  }
}

export function introDbWatchOnceKey(imdbId: string, type: 'intro' | 'recap'): string {
  return `${imdbId.toLowerCase()}:${type}`;
}

export function hasWatchedIntroDbSegmentOnce(imdbId: string, type: 'intro' | 'recap'): boolean {
  return watchedOnceSegments.has(introDbWatchOnceKey(imdbId, type));
}

export function rememberWatchedIntroDbSegmentOnce(imdbId: string, type: 'intro' | 'recap'): void {
  watchedOnceSegments.add(introDbWatchOnceKey(imdbId, type));
}

// Watch once must only count an intro that actually played. A resume point or
// a seek past the intro moves the playback position, but it does not play the
// intro, so only small forward steps between progress events add coverage.
const PLAYBACK_COVERAGE_MAX_STEP_SECONDS = 10;
const PLAYBACK_COVERAGE_STEP_ALLOWANCE_SECONDS = 2;
const PLAYBACK_COVERAGE_MAX_SPEED = 2;
const PLAYBACK_COVERAGE_REQUIRED_RATIO = 0.8;

export interface IntroDbPlaybackCoverage {
  ranges: Array<[number, number]>;
  lastPlaybackTime: number | null;
  lastObservedAtMs: number;
}

export function createIntroDbPlaybackCoverage(): IntroDbPlaybackCoverage {
  return { ranges: [], lastPlaybackTime: null, lastObservedAtMs: 0 };
}

function addPlaybackCoverageRange(
  ranges: Array<[number, number]>,
  start: number,
  end: number,
): void {
  let mergedStart = start;
  let mergedEnd = end;
  const kept: Array<[number, number]> = [];
  for (const [rangeStart, rangeEnd] of ranges) {
    if (rangeEnd < mergedStart || rangeStart > mergedEnd) {
      kept.push([rangeStart, rangeEnd]);
    } else {
      mergedStart = Math.min(mergedStart, rangeStart);
      mergedEnd = Math.max(mergedEnd, rangeEnd);
    }
  }
  kept.push([mergedStart, mergedEnd]);
  kept.sort((left, right) => left[0] - right[0]);
  ranges.splice(0, ranges.length, ...kept);
}

export function recordIntroDbPlaybackCoverage(
  coverage: IntroDbPlaybackCoverage,
  playbackTime: number,
  observedAtMs: number,
): void {
  if (!Number.isFinite(playbackTime) || playbackTime < 0 || !Number.isFinite(observedAtMs)) {
    return;
  }
  const previous = coverage.lastPlaybackTime;
  if (previous !== null) {
    const step = playbackTime - previous;
    const elapsedSeconds = Math.max(0, (observedAtMs - coverage.lastObservedAtMs) / 1000);
    const maximumStep = Math.min(
      PLAYBACK_COVERAGE_MAX_STEP_SECONDS,
      elapsedSeconds * PLAYBACK_COVERAGE_MAX_SPEED + PLAYBACK_COVERAGE_STEP_ALLOWANCE_SECONDS,
    );
    if (step > 0 && step <= maximumStep) {
      addPlaybackCoverageRange(coverage.ranges, previous, playbackTime);
    }
  }
  coverage.lastPlaybackTime = playbackTime;
  coverage.lastObservedAtMs = observedAtMs;
}

export function introDbPlaybackCoverageSeconds(
  coverage: IntroDbPlaybackCoverage | undefined,
  start: number,
  end: number,
): number {
  if (!coverage || !(end > start)) return 0;
  let covered = 0;
  for (const [rangeStart, rangeEnd] of coverage.ranges) {
    const overlap = Math.min(end, rangeEnd) - Math.max(start, rangeStart);
    if (overlap > 0) covered += overlap;
  }
  return covered;
}

export function hasPlayedIntroDbRange(
  coverage: IntroDbPlaybackCoverage | undefined,
  start: number,
  end: number,
): boolean {
  if (!(end > start)) return false;
  return introDbPlaybackCoverageSeconds(coverage, start, end)
    >= (end - start) * PLAYBACK_COVERAGE_REQUIRED_RATIO;
}

export function shouldAutoSkipIntroDbSegment(
  mode: IntroDbSkipMode,
  imdbId: string,
  type: 'intro' | 'recap',
): boolean {
  if (mode === 'always-skip') return true;
  if (mode === 'watch-once') return hasWatchedIntroDbSegmentOnce(imdbId, type);
  return false;
}

export function validateIntroDbSegment(
  type: IntroDbSegmentType,
  segment: IntroDbSegment | null,
  duration: number,
): ValidatedIntroDbSegment | null {
  if (
    !segment
    || !Number.isFinite(duration)
    || duration <= 0
    || !Number.isFinite(segment.start_sec)
    || !Number.isFinite(segment.end_sec)
    || segment.start_sec < 0
    || segment.end_sec <= segment.start_sec
    || segment.end_sec > duration + 2
  ) {
    return null;
  }

  const segmentDuration = segment.end_sec - segment.start_sec;
  const remoteOutroMinimumDuration = segment.source === 'theintrodb'
    || segment.source === 'introdb'
    ? 4
    : 5;
  const placementIsValid = type === 'intro' && segment.source === 'intro-skipper'
    ? segmentDuration >= 15 && segmentDuration <= 120 && segment.start_sec <= Math.min(15 * 60, duration * 0.5)
    : type === 'outro' && segment.source === 'intro-skipper-outro'
      ? segmentDuration >= 10
        && segmentDuration <= 12 * 60 + 2
        && segment.start_sec >= duration * 0.55
        && segment.end_sec >= duration - 2
    : type === 'intro'
      ? segmentDuration >= 5 && segmentDuration <= 240 && segment.start_sec <= Math.min(30 * 60, duration * 0.5)
    : type === 'recap'
      ? segmentDuration >= 5 && segmentDuration <= 480 && segment.start_sec <= Math.min(20 * 60, duration * 0.4)
      : segmentDuration >= remoteOutroMinimumDuration
        && segmentDuration <= 15 * 60
        && segment.start_sec >= duration * 0.55;

  return placementIsValid ? { ...segment, type } : null;
}

export async function fetchIntroDbSegments(
  imdbId: string | null,
  tmdbId: number,
  season: number,
  episode: number,
  durationSeconds: number,
): Promise<IntroDbSegments | null> {
  return window.electronAPI.introDb.getSegments(
    imdbId,
    tmdbId,
    season,
    episode,
    durationSeconds,
  );
}

export function introSegmentSourceLabel(segment: Pick<IntroDbSegment, 'source'>): string {
  if (segment.source === 'theintrodb') return 'TheIntroDB';
  if (segment.source === 'intro-skipper' || segment.source === 'intro-skipper-outro') return 'Intro Skipper';
  if (segment.source === 'chapter') return 'Chapter';
  return 'IntroDB';
}
