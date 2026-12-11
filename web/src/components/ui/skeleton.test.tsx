// @vitest-environment jsdom
import { afterEach, describe, expect, it } from 'vitest';
import { cleanup, render, screen } from '@testing-library/react';
import { LoadingRegion, PageSkeleton, Skeleton, UpdatingIndicator } from './skeleton';

afterEach(cleanup);

describe('loading placeholders', () => {
  it('hides bars from screen readers and announces the region once', () => {
    render(<LoadingRegion label="Loading employees"><Skeleton className="h-4" /><Skeleton className="h-4" /></LoadingRegion>);
    const status = screen.getByRole('status');
    expect(status.textContent).toBe('Loading employees');
    // A busy live region isn't announced, so the busy flag sits on the wrapper.
    expect(status.hasAttribute('aria-busy')).toBe(false);
    const region = status.parentElement!;
    expect(region.getAttribute('aria-busy')).toBe('true');
    expect(region.querySelector('[aria-hidden="true"]')?.contains(status)).toBe(false);
    expect(region.querySelectorAll('[aria-hidden="true"] div').length).toBe(2);
  });

  it('stays still, so it costs nothing to draw and never moves for people who turn motion off', () => {
    const { container } = render(<Skeleton />);
    expect(container.firstElementChild?.className).not.toContain('animate');
  });

  it('gives a page shell a label for screen readers', () => {
    render(<PageSkeleton label="Loading workspace" />);
    expect(screen.getByRole('status').textContent).toBe('Loading workspace');
  });

  it('keeps the updating label in place and announces it only while active', () => {
    const { rerender } = render(<UpdatingIndicator active={false} />);
    const status = screen.getByRole('status');
    // The text is always laid out (invisible), so nothing moves when it appears.
    expect(status.textContent).toBe('Updating…');
    expect(status.querySelector('span[aria-hidden="true"]')?.textContent).toBe('Updating…');
    rerender(<UpdatingIndicator active />);
    expect(screen.getByRole('status').querySelector('span[aria-hidden="true"]')).toBeNull();
    expect(screen.getByRole('status').textContent).toBe('Updating…');
  });
});
