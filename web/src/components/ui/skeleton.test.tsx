// @vitest-environment jsdom
import { afterEach, describe, expect, it } from 'vitest';
import { cleanup, render, screen } from '@testing-library/react';
import { LoadingRegion, PageSkeleton, Skeleton, UpdatingIndicator } from './skeleton';

afterEach(cleanup);

describe('loading placeholders', () => {
  it('hides bars from screen readers and names the region once', () => {
    render(<LoadingRegion label="Loading employees"><Skeleton className="h-4" /><Skeleton className="h-4" /></LoadingRegion>);
    const status = screen.getByRole('status');
    expect(status.getAttribute('aria-busy')).toBe('true');
    expect(status.textContent).toBe('Loading employees');
    expect(status.querySelectorAll('[aria-hidden="true"]').length).toBeGreaterThan(0);
  });

  it('pulses only when motion is allowed', () => {
    const { container } = render(<Skeleton />);
    expect(container.firstElementChild?.className).toContain('motion-safe:animate-pulse');
    expect(container.firstElementChild?.className).not.toMatch(/(^|\s)animate-pulse/);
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
