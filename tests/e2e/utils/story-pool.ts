import type { BrowserContext, Page } from '@playwright/test';

/** Pages an audit loads stories in at the same time. */
const PAGES = 4;

/**
 * Run `check` once on every story, several pages at a time: one page at a time,
 * the 600+ stories do not fit inside the audits' time limits in WebKit.
 *
 * `check` returns true when the page is dead, so the next story gets a new one.
 * `lost` is called for a story that no page could be opened for.
 */
export async function forEachStory<S>(
  context: BrowserContext,
  first: Page,
  stories: S[],
  check: (page: Page, story: S) => Promise<boolean>,
  lost: (story: S) => void = () => {}
): Promise<void> {
  const queue = [...stories];
  let processed = 0;

  const drain = async (page: Page) => {
    let dead = false;
    for (let story = queue.shift(); story; story = queue.shift()) {
      if (dead) {
        try {
          page = await context.newPage();
          dead = false;
        } catch {
          lost(story);
          continue;
        }
      }
      dead = await check(page, story);
      processed++;
      if (processed % 50 === 0) {
        console.log(`  ...${processed}/${stories.length} stories checked`);
      }
    }
  };

  const others = await Promise.all(
    Array.from({ length: PAGES - 1 }, () => context.newPage())
  );
  await Promise.all([first, ...others].map(drain));
}
