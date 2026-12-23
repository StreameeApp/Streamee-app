import assert from 'node:assert/strict';
import test from 'node:test';
import {
  createDetectedSegmentPublisher,
  SEGMENT_PUBLISH_ATTEMPTS,
} from '../src/renderer/services/detected-segment-publisher.ts';

const intro = [{ kind: 'intro', start_sec: 1, end_sec: 30 }];

function setup(names: Array<string | null> = [], failures = 0) {
  const sent: string[] = [];
  const errors: unknown[] = [];
  const state = { disposed: false, waits: 0 };
  const publish = createDetectedSegmentPublisher<(typeof intro)[number]>({
    send: async (_segments, filename) => {
      if (failures-- > 0) throw new Error('MPV item changed');
      sent.push(filename);
    },
    currentFilename: async () => names.shift() ?? null,
    isDisposed: () => state.disposed,
    onFailure: (error) => errors.push(error),
    wait: async () => { state.waits += 1; },
  });
  return { publish, sent, errors, state };
}

test('segments wait for the file name when detection finishes first', async () => {
  const { publish, sent, errors } = setup([null, '', 'show.S01E02.mkv']);
  await publish('', intro, (name) => name.includes('E02'));
  assert.deepEqual(sent, ['show.S01E02.mkv']);
  await publish('show.S01E02.mkv', intro, () => true);
  assert.equal(sent.length, 1, 'the same segments are not sent twice');
  assert.equal(errors.length, 0);
});

test('segments are never sent to a different episode', async () => {
  const { publish, sent } = setup(['show.S01E03.mkv']);
  await publish('', intro, (name) => name.includes('E02'));
  assert.deepEqual(sent, []);
});

test('a refused update is tried again, and the attempts are limited', async () => {
  const recovers = setup([], 2);
  await recovers.publish('a.mkv', intro, () => true);
  assert.deepEqual(recovers.sent, ['a.mkv']);

  const fails = setup([], 100);
  await fails.publish('a.mkv', intro, () => true);
  assert.equal(fails.errors.length, 1, 'one report for each failed update');
  assert.equal(fails.state.waits, SEGMENT_PUBLISH_ATTEMPTS - 1);
});

test('a newer update replaces a waiting one', async () => {
  const { publish, sent, errors } = setup();
  const waiting = publish('', intro, () => true);
  await publish('b.mkv', intro, () => true);
  await waiting;
  assert.deepEqual(sent, ['b.mkv']);
  assert.equal(errors.length, 0);
});
