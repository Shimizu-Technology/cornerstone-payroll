// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ArchivedListSection } from './ArchivedListSection';

afterEach(() => {
  cleanup();
});

describe('ArchivedListSection', () => {
  it('returns null when count is 0 or negative', () => {
    const { container, rerender } = render(
      <ArchivedListSection label="Revoked" count={0} data-testid="revoked-section">
        <p>Audit Tablet</p>
      </ArchivedListSection>,
    );

    expect(container.firstChild).toBeNull();
    expect(screen.queryByTestId('revoked-section')).toBeNull();

    rerender(
      <ArchivedListSection label="Archived" count={-2} data-testid="revoked-section">
        <p>Audit Tablet</p>
      </ArchivedListSection>,
    );

    expect(container.firstChild).toBeNull();
  });

  it('renders collapsed by default with accessible disclosure wiring, count badge, and optional description', () => {
    render(
      <ArchivedListSection
        label="Revoked"
        count={10}
        description="Kept for audit history"
        data-testid="revoked-section"
      >
        <ul>
          <li>Audit Tablet 20261210</li>
        </ul>
      </ArchivedListSection>,
    );

    const section = screen.getByTestId('revoked-section');
    expect(section.tagName).toBe('SECTION');

    const toggle = screen.getByTestId('revoked-section-toggle');
    expect(toggle.tagName).toBe('BUTTON');
    expect(toggle.getAttribute('type')).toBe('button');
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(toggle.textContent).toContain('Revoked');
    expect(toggle.textContent).toContain('(10)');
    expect(toggle.textContent).toContain('Kept for audit history');
    expect(toggle.className).toContain('min-h-11');

    const panelId = toggle.getAttribute('aria-controls');
    expect(panelId).toBeTruthy();

    const panel = screen.getByTestId('revoked-section-panel');
    expect(panel.id).toBe(panelId);
    expect(panel.hidden).toBe(true);
    expect(screen.queryByText('Audit Tablet 20261210')).toBeNull();
  });

  it('expands and collapses when clicked and notifies onOpenChange', () => {
    const onOpenChange = vi.fn();

    render(
      <ArchivedListSection
        label="Archived"
        count={4}
        onOpenChange={onOpenChange}
        data-testid="archived-section"
      >
        <p>Former Site A</p>
      </ArchivedListSection>,
    );

    const toggle = screen.getByRole('button', { name: /Archived\s*\(4\)/ });
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(screen.queryByText('Former Site A')).toBeNull();

    fireEvent.click(toggle);
    expect(toggle.getAttribute('aria-expanded')).toBe('true');
    expect(screen.getByTestId('archived-section-panel').hidden).toBe(false);
    expect(screen.getByText('Former Site A')).toBeTruthy();
    expect(onOpenChange).toHaveBeenLastCalledWith(true);

    fireEvent.click(toggle);
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(screen.getByTestId('archived-section-panel').hidden).toBe(true);
    expect(screen.queryByText('Former Site A')).toBeNull();
    expect(onOpenChange).toHaveBeenLastCalledWith(false);
  });

  it('respects defaultOpen=true and controlled open state', () => {
    const onOpenChange = vi.fn();
    const { rerender } = render(
      <ArchivedListSection label="Inactive" count={2} defaultOpen data-testid="inactive-section">
        <p>Legacy Category</p>
      </ArchivedListSection>,
    );

    expect(screen.getByTestId('inactive-section-toggle').getAttribute('aria-expanded')).toBe('true');
    expect(screen.getByText('Legacy Category')).toBeTruthy();

    rerender(
      <ArchivedListSection
        label="Inactive"
        count={2}
        open={false}
        onOpenChange={onOpenChange}
        data-testid="inactive-section"
      >
        <p>Legacy Category</p>
      </ArchivedListSection>,
    );

    const toggle = screen.getByTestId('inactive-section-toggle');
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(screen.queryByText('Legacy Category')).toBeNull();

    fireEvent.click(toggle);
    expect(onOpenChange).toHaveBeenCalledWith(true);
    // Still controlled as false until parent updates prop
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
  });
});
