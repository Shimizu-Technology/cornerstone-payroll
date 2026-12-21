import { readFileSync } from 'node:fs';
import { expect, test } from '@playwright/test';

// Regenerate with UPDATE_WEBSITE_PARITY=1 bundle exec rspec spec/services/website_training_parity_spec.rb in api.
const files: Record<string, string> = JSON.parse(readFileSync('e2e/fixtures/website-training.json', 'utf8'));
const root = '/website-preview/employer_business';
const data = files['/index.html'].match(/id="tenant-site-data">(.*?)<\/script>/)![1];
const csp = files['/_headers'].match(/Content-Security-Policy: (.*)/)![1];

for (const width of [390, 1280]) {
  test('training preview matches the release at ' + width, async ({ page }) => {
    test.setTimeout(90000);
    await page.setViewportSize({ width, height: 900 });
    await page.emulateMedia({ colorScheme: 'light', reducedMotion: 'reduce' });
    const analytics: string[] = [];
    await page.route('https://www.googletagmanager.com/**', route => {
      analytics.push(route.request().url());
      return route.abort();
    });
    await page.route('https://player.vimeo.com/**', route => route.abort());
    await page.route('https://images.unsplash.com/**', route => {
      const dir = process.env.TOUR_PHOTOS;
      const id = new URL(route.request().url()).pathname.slice(7);
      return dir ? route.fulfill({ path: dir + '/' + id + '.jpg' }) : route.fulfill({
        contentType: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg" width="800" height="500"><rect width="100%" height="100%" fill="white"/></svg>',
      });
    });
    await page.route('https://example.com/**', route => {
      const path = new URL(route.request().url()).pathname;
      if (path.startsWith('/assets/media/')) return route.fulfill({ contentType: 'image/png', body: Buffer.from(files[path], 'base64') });
      if (path.endsWith('.js')) return route.fulfill({ contentType: 'application/javascript', body: files[path] });
      if (path.endsWith('.css')) return route.fulfill({ contentType: 'text/css', body: files[path] });
      if (!path.endsWith('/')) return route.abort();
      const body = files[path + 'index.html'];
      expect(body).not.toMatch(/r2\.cloudflarestorage|X-Amz-|\/api\/v1\/(?!public\/website_forms)/);
      return route.fulfill({ contentType: 'text/html', headers: { 'Content-Security-Policy': csp }, body });
    });
    await page.route('**/website-preview/employer_business**', async route => {
      const response = await route.fetch();
      const body = (await response.text()).replace('<head>', '<head><script type="application/json" id="tenant-site-data">' + data + '</script>');
      await route.fulfill({ response, body });
    });
    expect(csp).toContain("script-src 'self' https://www.googletagmanager.com;");
    expect(csp).toContain("connect-src https://forms.example.com https://www.google-analytics.com https://region1.google-analytics.com;");
    expect(csp).not.toContain('unsafe-inline');
    const content = async () => {
      await expect(page.locator('main h1')).toBeVisible();
      await expect(page.locator('meta[property="og:site_name"]')).toHaveAttribute('content', 'Harbor Finch Expeditions');
      await expect(page.locator('script[type="application/ld+json"]')).toHaveCount(1);
      expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
      return page.locator('main').evaluate((main, prefix) => ({
        schema: JSON.parse(document.querySelector('script[type="application/ld+json"]')!.textContent!),
        icon: document.querySelector('link[rel="icon"][href^="/assets/media/"]')?.getAttribute('href'),
        tags: Object.fromEntries([...document.querySelectorAll('meta[property^="og:"],meta[name^="twitter:"]')].map(el => [el.getAttribute('property') || el.getAttribute('name'), el.getAttribute('content')])),
        headings: [...main.querySelectorAll('h1,h2,h3')].map(el => el.textContent?.trim()),
        media: [...main.querySelectorAll('img,iframe')].map(el => el.getAttribute('src')),
        links: [...main.querySelectorAll('a')].map(el => el.getAttribute('href')?.replace(prefix, '').replace(/\/$/, '')).sort(),
        topics: [...main.querySelectorAll('option')].slice(1).map(el => el.textContent),
        details: main.innerText.match(/\$\d+|3 hours|2 hours|Full day/g),
      }), root);
    };
    for (const [slug, label] of [['', 'home'], ['services', 'programs'], ['about', 'team'], ['contact', 'contact'], ['field-notes', 'notes']]) {
      analytics.length = 0;
      await page.goto(root + (slug ? '/' + slug : ''));
      const preview = await content();
      expect(analytics).toHaveLength(0);
      await expect(page.locator('script[src*="analytics"],script[src*="googletagmanager"]')).toHaveCount(0);
      await page.goto('https://example.com/' + (slug ? slug + '/' : ''));
      expect(await content()).toEqual(preview);
      expect(analytics).toHaveLength(1);
      if (slug === 'field-notes') expect(preview.media[0]).toMatch(/^\/assets\/media\/[0-9a-f]{64}\.png$/);
      if (slug === 'contact') await expect(page.locator('main select[name="topic"]')).toBeVisible();
      const icon = await page.locator('link[rel="icon"]').getAttribute('href');
      expect(icon).toMatch(/^\/assets\/media\/[0-9a-f]{64}\.png$/);
      await expect(page.locator('meta[property="og:image"]')).toHaveAttribute('content', 'https://example.com' + icon);
      const json = JSON.parse(await page.locator('script[type="application/ld+json"]').innerText());
      expect(json.name).toBe('Harbor Finch Expeditions');
      if (process.env.TOUR_EVIDENCE && label !== 'notes') {
        await page.locator('img').evaluateAll(images => Promise.all(images.map(img => { img.loading = 'eager'; return img.decode(); })));
        await page.screenshot({ path: process.env.TOUR_EVIDENCE + '/' + label + '-' + width + '.png', fullPage: true });
      }
    }
  });
}
