/** @vitest-environment jsdom */
import { afterEach, expect, it } from 'vitest';
import { readFileSync } from 'node:fs';
import terms from '../../deploy/employee/legal/employee-terms-2026-12-11.html?raw';
import privacy from '../../deploy/employee/legal/employee-privacy-2026-12-11.html?raw';
import privacyOregon from '../../deploy/employee/legal/employee-privacy-2026-12-12.html?raw';

const stylesheet = readFileSync('deploy/employee/legal/employee-legal.css', 'utf8');

afterEach(() => {
  document.body.removeAttribute('data-status');
  document.body.replaceChildren();
});

it.each([
  ['terms', 'Employee App Terms of Use', terms, '2026-12-11'],
  ['privacy', 'Employee Privacy Notice', privacy, '2026-12-11'],
  ['privacy', 'Employee Privacy Notice', privacyOregon, '2026-12-12'],
])('shows the versioned %s page and hides the draft notice for approved status', (_slug, title, html, version) => {
  const page = new DOMParser().parseFromString(html, 'text/html');
  document.body.setAttribute('data-status', page.body.getAttribute('data-status') ?? '');
  document.body.innerHTML = page.body.innerHTML;
  const style = document.createElement('style');
  style.textContent = stylesheet;
  document.body.append(style);

  expect(document.body.dataset.status).toBe('approved');
  expect(document.querySelector('main h1')?.textContent).toBe(title);
  expect(document.querySelector('.version')?.textContent).toContain(`Version ${version}`);
  expect(document.querySelector('time')?.dateTime).toBe(version);
  for (const link of document.querySelectorAll('header a, footer a')) {
    expect(getComputedStyle(link).minHeight).toBe('44px');
  }
  const notice = document.querySelector('.draft-notice')!;
  expect(notice.textContent).toBe('Draft — pending legal review');
  expect(getComputedStyle(notice).display).toBe('none');

  document.body.dataset.status = 'draft';
  expect(getComputedStyle(notice).display).not.toBe('none');
});

it.each([privacy, privacyOregon])('links the employee privacy notice to platform support', (html) => {
  const page = new DOMParser().parseFromString(html, 'text/html');
  const supportLink = page.querySelector('main a[href="mailto:support@shimizu-technology.com"]');

  expect(supportLink?.textContent?.trim()).toBe('support@shimizu-technology.com');
});

it('changes only the hosting locations in the 2026-12-12 privacy notice', () => {
  const text = (html: string) => new DOMParser().parseFromString(html, 'text/html').querySelector('main')!.textContent!;
  const oregon = text(privacyOregon);

  expect(oregon).toContain('Render (United States, Oregon)');
  expect(oregon).toContain('Neon (United States, Oregon)');
  expect(oregon).toContain('hosted in the United States (Oregon)');
  expect(oregon).not.toContain('Singapore');
  // Recorded Terms versions point at the 2026-12-11 notice, so it keeps its wording.
  expect(text(privacy)).toContain('hosted in Singapore');
});
