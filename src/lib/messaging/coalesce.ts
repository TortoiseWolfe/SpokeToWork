/**
 * Collapse a burst of "refresh now" requests into at most one run in flight
 * plus one queued run.
 *
 * The messages page refreshes the thread from the realtime insert handler,
 * the delivery/read update handler, the reconnect handler and the 10 s poll.
 * Loading a page marks the other person's messages as delivered, and every
 * such update fires the update handler again, so one open conversation
 * produced hundreds of simultaneous history requests. The browser ran out of
 * connections (ERR_INSUFFICIENT_RESOURCES) and the "load older messages"
 * request behind them never got to run (issue 151).
 *
 * While a run is in flight, further calls only record that another run is
 * wanted; when the run ends, exactly one more run starts. Every caller gets
 * a promise that settles when a run that started after its call has finished.
 *
 * `minGapMs` makes the queued run wait that long after the previous one
 * finished, so a steady stream of events costs at most one run per gap
 * instead of back-to-back runs.
 */
export function coalesce(
  run: () => Promise<void>,
  minGapMs = 0
): () => Promise<void> {
  let running = false;
  let again = false;
  let waiters: Array<() => void> = [];

  const loop = async () => {
    running = true;
    try {
      let first = true;
      do {
        if (!first && minGapMs > 0) {
          await new Promise((r) => setTimeout(r, minGapMs));
        }
        first = false;
        again = false;
        const batch = waiters;
        waiters = [];
        try {
          await run();
        } catch {
          // The caller's run handles its own errors; keep the loop alive.
        }
        batch.forEach((resolve) => resolve());
      } while (again);
    } finally {
      running = false;
    }
  };

  return () =>
    new Promise<void>((resolve) => {
      waiters.push(resolve);
      if (running) {
        again = true;
        return;
      }
      void loop();
    });
}
