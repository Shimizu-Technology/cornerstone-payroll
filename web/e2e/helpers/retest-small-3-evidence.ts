import { expect, type Locator, type Page } from '@playwright/test';

const evidenceDir = process.env.RETEST_SMALL_3_EVIDENCE;
export const retestBaseline = process.env.RETEST_SMALL_3_BASELINE === '1';
export const retestWidths = [390, 1280];

export async function retestViewport(page: Page, width: number): Promise<void> {
  await page.setViewportSize({ width, height: width === 390 ? 844 : 900 });
  await page.emulateMedia({ reducedMotion: 'reduce' });
}

export async function retestShot(page: Page, area: Locator, name: string, width: number): Promise<void> {
  await expect(area).toBeVisible();
  await area.scrollIntoViewIfNeeded();
  if (!retestBaseline) {
    const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
    expect(overflow).toBeLessThanOrEqual(1);
  }
  if (!evidenceDir) return;
  await page.evaluate(() => document.fonts.ready);
  const phase = retestBaseline ? 'before' : 'after';
  await page.screenshot({ path: `${evidenceDir}/${phase}-${width}-${name}.png` });
}
