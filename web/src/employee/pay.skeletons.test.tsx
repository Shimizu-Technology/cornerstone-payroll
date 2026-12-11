// @vitest-environment jsdom
import { afterEach, describe, expect, it } from 'vitest';
import { cleanup, render, screen } from '@testing-library/react';
import { LatestPaySkeleton, PayListSkeleton } from './pay';

afterEach(cleanup);

describe('employee pay placeholders', () => {
  it.each([
    ['Latest pay', <LatestPaySkeleton />, 'Loading your pay'],
    ['the pay list', <PayListSkeleton />, 'Loading your pay stubs'],
  ])('%s says what is loading once and hides its bars from screen readers', (_name, element, label) => {
    const { container } = render(element);
    const status = screen.getByRole('status');
    expect(status.textContent).toBe(label);
    // The status itself isn't busy, so it's announced; its region is.
    expect(status.hasAttribute('aria-busy')).toBe(false);
    expect(status.closest('[aria-busy="true"]')).not.toBeNull();
    const bars = [...container.querySelectorAll('.emp-skel')];
    expect(bars.length).toBeGreaterThan(2);
    for (const bar of bars) expect(bar.closest('[aria-hidden="true"]')).not.toBeNull();
  });
});
