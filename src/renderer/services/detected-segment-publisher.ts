export const SEGMENT_PUBLISH_ATTEMPTS = 6;
export const SEGMENT_PUBLISH_RETRY_MS = 750;

interface DetectedSegmentPublisherOptions<Segment> {
  send: (segments: Segment[], filename: string) => Promise<void>;
  /** The file name that MPV reports now, or null while it opens a file. */
  currentFilename: () => Promise<string | null>;
  isDisposed: () => boolean;
  onFailure: (error: unknown) => void;
  wait?: (ms: number) => Promise<void>;
}

const waitFor = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

/**
 * Sends the detected segments of an episode to MPV. The first detection can
 * finish before MPV reports a file name, and no later event is certain (for
 * example when playback is paused), so the publisher tries again by itself.
 */
export function createDetectedSegmentPublisher<Segment>({
  send,
  currentFilename,
  isDisposed,
  onFailure,
  wait = waitFor,
}: DetectedSegmentPublisherOptions<Segment>) {
  let generation = 0;
  let activeSignature: string | null = null;
  let publishedSignature: string | null = null;

  return async function publish(
    filename: string,
    segments: Segment[],
    /** Checks that a file name read later still belongs to this episode. */
    isSameEpisode: (filename: string) => boolean,
  ): Promise<void> {
    const signature = JSON.stringify([filename, segments]);
    if (signature === publishedSignature || signature === activeSignature) return;

    const run = ++generation;
    const isCurrent = () => run === generation && !isDisposed();
    activeSignature = signature;
    let failure: unknown = new Error('MPV did not report a file name');
    try {
      for (let attempt = 0; attempt < SEGMENT_PUBLISH_ATTEMPTS; attempt += 1) {
        if (attempt > 0) await wait(SEGMENT_PUBLISH_RETRY_MS);
        if (!isCurrent()) return;
        try {
          let target = filename;
          if (!target.trim()) {
            target = (await currentFilename()) ?? '';
            if (!isCurrent()) return;
            if (!target.trim()) continue;
            if (!isSameEpisode(target)) return;
          }
          await send(segments, target);
          if (isCurrent()) publishedSignature = JSON.stringify([target, segments]);
          return;
        } catch (error) {
          failure = error;
        }
      }
      if (isCurrent()) onFailure(failure);
    } finally {
      if (run === generation) activeSignature = null;
    }
  };
}
