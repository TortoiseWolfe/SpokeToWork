import { describe, it, expect, vi } from 'vitest';
import { coalesce } from '../coalesce';

function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>((r) => {
    resolve = r;
  });
  return { promise, resolve };
}

describe('coalesce', () => {
  it('runs once for a single call', async () => {
    let runs = 0;
    const refresh = coalesce(async () => {
      runs++;
    });
    await refresh();
    expect(runs).toBe(1);
  });

  it('turns a burst of 200 calls during one run into that run plus one more', async () => {
    let runs = 0;
    const gates = [deferred(), deferred()];
    const refresh = coalesce(async () => {
      const gate = gates[runs++];
      await gate?.promise;
    });

    const first = refresh();
    const burst = Array.from({ length: 200 }, () => refresh());
    expect(runs).toBe(1);

    gates[0].resolve();
    await first;
    await Promise.resolve();
    expect(runs).toBe(2);

    gates[1].resolve();
    await Promise.all(burst);
    expect(runs).toBe(2);
  });

  it('runs again for a call made after everything settled', async () => {
    let runs = 0;
    const refresh = coalesce(async () => {
      runs++;
    });
    await refresh();
    await refresh();
    expect(runs).toBe(2);
  });

  it('keeps going and resolves callers when a run throws', async () => {
    let runs = 0;
    const refresh = coalesce(async () => {
      runs++;
      if (runs === 1) throw new Error('boom');
    });
    await expect(refresh()).resolves.toBeUndefined();
    await refresh();
    expect(runs).toBe(2);
  });

  it('waits minGapMs before the queued run', async () => {
    vi.useFakeTimers();
    try {
      let runs = 0;
      const refresh = coalesce(async () => {
        runs++;
      }, 300);
      const first = refresh();
      const second = refresh();
      await vi.advanceTimersByTimeAsync(0);
      expect(runs).toBe(1);
      await vi.advanceTimersByTimeAsync(299);
      expect(runs).toBe(1);
      await vi.advanceTimersByTimeAsync(2);
      expect(runs).toBe(2);
      await Promise.all([first, second]);
    } finally {
      vi.useRealTimers();
    }
  });
});
