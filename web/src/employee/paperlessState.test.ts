import { expect, it } from 'vitest';
import { PAPERLESS_TODAY_AND_LATER, paperlessLine } from './paperlessState';

it('says what choosing does only while it is true', () => {
  // Before paperless delivery starts: the answer is only saved.
  expect(paperlessLine({ paperContinues: true, electronicOnlyReady: false })).toBe(PAPERLESS_TODAY_AND_LATER);
  // Started, and this person hasn't said yes: paper still comes until they do.
  expect(paperlessLine({ paperContinues: true, electronicOnlyReady: true }))
    .toBe('Paperless delivery has started. Paper copies still come until you say yes; then you get yours only in this app.');
  // Started, but their yes was to older terms: it doesn't stop paper, and the line says why.
  expect(paperlessLine({ paperContinues: true, electronicOnlyReady: true, status: 'consented' }))
    .toBe('The terms changed after you said yes. Paper copies still come until you say yes to the new ones; then you get yours only in this app.');
  expect(paperlessLine({ paperContinues: true, electronicOnlyReady: false, status: 'consented' })).toBe(PAPERLESS_TODAY_AND_LATER);
  // Paper has stopped for this person.
  expect(paperlessLine({ paperContinues: false, electronicOnlyReady: true })).toBe('Yours come only in this app. No paper copy is sent.');
  expect(paperlessLine({ paperContinues: false, electronicOnlyReady: false })).toBe('Yours come only in this app. No paper copy is sent.');
});
