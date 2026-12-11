import { readFileSync } from 'node:fs';
import { basename, dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { BrowserContext, Page } from '@playwright/test';

const FONTS_DIR = join(dirname(fileURLToPath(import.meta.url)), '..', 'fonts');
/**
 * The saved stylesheet with each font file inlined as a data: URL. WebKit refuses a font
 * file answered by route.fulfill (a "WebKitBlobResource error 1" console error), so the
 * files never go over the network at all.
 */
const FONTS_CSS = readFileSync(join(FONTS_DIR, 'fonts.css'), 'utf8').replace(
  /url\((https:\/\/fonts\.gstatic\.com\/[^)]+)\)/g,
  (_, url: string) => `url(data:font/woff2;base64,${readFileSync(join(FONTS_DIR, basename(new URL(url).pathname))).toString('base64')})`,
);

/**
 * Google Fonts, offline: every stylesheet request gets the saved latin and latin-ext
 * faces with the files from e2e/fonts inlined. Anything still asked of fonts.gstatic.com
 * is a 404, which the kiosk console check reports, so a stylesheet change can't slip by.
 */
export async function serveFonts(target: BrowserContext | Page): Promise<void> {
  await target.route('https://fonts.googleapis.com/**', (route) => route.fulfill({ status: 200, contentType: 'text/css', body: FONTS_CSS }));
  await target.route('https://fonts.gstatic.com/**', (route) => route.fulfill({ status: 404, body: '' }));
}
