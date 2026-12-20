import { describe, expect, it } from 'vitest';

import {
  EMBEDDING_PAGE_SIZE,
  forEachPageByUpdatedKeyset,
  runWithConcurrency,
  TAIL_PULL_CONCURRENCY,
} from './sync.js';

describe('runWithConcurrency', () => {
  it('never exceeds the concurrency limit and runs every task', async () => {
    let active = 0;
    let peak = 0;
    const completed: number[] = [];

    const tasks = Array.from({ length: 8 }, (_, idx) => async () => {
      active += 1;
      peak = Math.max(peak, active);
      await new Promise((r) => setTimeout(r, 10));
      completed.push(idx);
      active -= 1;
    });

    await runWithConcurrency(tasks, TAIL_PULL_CONCURRENCY);
    expect(peak).toBeLessThanOrEqual(TAIL_PULL_CONCURRENCY);
    expect(completed.sort((a, b) => a - b)).toEqual([0, 1, 2, 3, 4, 5, 6, 7]);
  });

  it('stops launching remaining tasks after the first failure', async () => {
    const started: number[] = [];
    const tasks = [
      () => {
        started.push(0);
        return Promise.reject(new Error('boom'));
      },
      async () => {
        started.push(1);
        await new Promise((r) => setTimeout(r, 10));
      },
      () => {
        started.push(2);
        return Promise.resolve();
      },
    ];

    await expect(runWithConcurrency(tasks, 2)).rejects.toThrow('boom');
    expect(started).not.toContain(2);
  });
});

describe('forEachPageByUpdatedKeyset', () => {
  it('persists and checkpoints every page before fetching the next page', async () => {
    interface Row {
      recipe_id: string;
      updated_at: string;
    }

    const pages: Row[][] = [
      [
        { recipe_id: 'r1', updated_at: '2026-07-19T00:00:01Z' },
        { recipe_id: 'r2', updated_at: '2026-07-19T00:00:02Z' },
      ],
      [
        { recipe_id: 'r3', updated_at: '2026-07-19T00:00:03Z' },
        { recipe_id: 'r4', updated_at: '2026-07-19T00:00:04Z' },
      ],
    ];

    const checkpoints: Array<{ ts: string; id: string }> = [];
    let call = 0;

    await expect(
      forEachPageByUpdatedKeyset<Row>(
        () => {
          const idx = call;
          call += 1;
          if (idx === 0) return Promise.resolve({ data: pages[0]!, error: null });
          return Promise.resolve({
            data: null,
            error: { message: 'canceling statement due to statement timeout' },
          });
        },
        { ts: '', id: '' },
        (_rows, next) => {
          checkpoints.push(next);
        },
        {
          pageSize: 2,
          idOf: (r) => r.recipe_id,
        },
      ),
    ).rejects.toThrow('statement timeout');

    // Page 1 must have been checkpointed before page 2 failed so the next
    // sync resumes from r2 instead of restarting from 0.
    expect(checkpoints).toEqual([{ ts: '2026-07-19T00:00:02Z', id: 'r2' }]);
    expect(EMBEDDING_PAGE_SIZE).toBe(250);
  });

  it('stops cleanly when a short final page arrives', async () => {
    const seen: string[] = [];
    const total = await forEachPageByUpdatedKeyset<{ id: string; updated_at: string }>(
      (cur) => {
        if (cur.id === '') {
          return Promise.resolve({
            data: [
              { id: 'a', updated_at: '2026-07-19T00:00:01Z' },
              { id: 'b', updated_at: '2026-07-19T00:00:01Z' },
            ],
            error: null,
          });
        }
        expect(cur).toEqual({ ts: '2026-07-19T00:00:01Z', id: 'b' });
        return Promise.resolve({
          data: [{ id: 'c', updated_at: '2026-07-19T00:00:02Z' }],
          error: null,
        });
      },
      { ts: '', id: '' },
      (rows) => {
        seen.push(...rows.map((r) => r.id));
      },
      { pageSize: 2 },
    );

    expect(total).toBe(3);
    expect(seen).toEqual(['a', 'b', 'c']);
  });

  it('aborts without writing or checkpointing when cancelled mid-fetch', async () => {
    const ac = new AbortController();
    const writes: string[] = [];

    await expect(
      forEachPageByUpdatedKeyset<{ id: string; updated_at: string }>(
        () => {
          ac.abort();
          return Promise.resolve({
            data: [{ id: 'a', updated_at: '2026-07-19T00:00:01Z' }],
            error: null,
          });
        },
        { ts: '', id: '' },
        (rows) => {
          writes.push(...rows.map((r) => r.id));
        },
        { pageSize: 2, signal: ac.signal },
      ),
    ).rejects.toThrow('pull aborted');

    expect(writes).toEqual([]);
  });
});
