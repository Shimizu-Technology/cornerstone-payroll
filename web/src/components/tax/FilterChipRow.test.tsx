// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { FilterChip, FilterChipDivider, FilterChipRow } from './FilterChipRow';

afterEach(() => cleanup());

describe('FilterChipRow', () => {
  it('renders a single-line horizontally scrolling chip row with accessible labels and 44px mobile touch targets', async () => {
    const onFirm = vi.fn();
    const onMine = vi.fn();
    render(
      <FilterChipRow ariaLabel="Task filters">
        <FilterChip label="Firm tasks" active onClick={onFirm} />
        <FilterChip label="My tasks" active={false} onClick={onMine} count={4} />
        <FilterChipDivider />
        <FilterChip label="Open" active onClick={() => undefined} />
      </FilterChipRow>,
    );

    const group = screen.getByRole('group', { name: 'Task filters' });
    expect(group.hasAttribute('data-scroll-row')).toBe(true);
    expect(group.className).toContain('flex-nowrap');
    expect(group.className).toContain('overflow-x-auto');
    expect(group.className).toContain('whitespace-nowrap');
    expect(group.className).toContain('gap-2');

    const firm = screen.getByRole('button', { name: 'Firm tasks' });
    const mine = screen.getByRole('button', { name: /My tasks/ });
    expect(firm.getAttribute('aria-pressed')).toBe('true');
    expect(firm.className).toContain('min-h-11');
    expect(mine.getAttribute('aria-pressed')).toBe('false');
    expect(mine.textContent).toContain('4');

    await userEvent.click(mine);
    expect(onMine).toHaveBeenCalledTimes(1);
    expect(onFirm).not.toHaveBeenCalled();
  });

  it('toggles the collapsible More filters panel and shows the active hidden-filter count badge', async () => {
    render(
      <FilterChipRow
        ariaLabel="Task filters"
        activeMoreCount={2}
        moreFilters={<div><label htmlFor="extra-priority">Priority</label><select id="extra-priority"><option>High</option></select></div>}
      >
        <FilterChip label="Open" active onClick={() => undefined} />
      </FilterChipRow>,
    );

    const toggle = screen.getByRole('button', { name: /More filters/ });
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(screen.getByLabelText('2 active').textContent).toBe('2');
    expect(screen.queryByLabelText('Priority')).toBeNull();

    await userEvent.click(toggle);
    expect(toggle.getAttribute('aria-expanded')).toBe('true');
    expect(screen.getByLabelText('Priority')).toBeTruthy();

    await userEvent.click(toggle);
    expect(toggle.getAttribute('aria-expanded')).toBe('false');
    expect(screen.queryByLabelText('Priority')).toBeNull();
  });

  it('supports controlled open state via moreOpen and onMoreOpenChange', async () => {
    const onChange = vi.fn();
    const { rerender } = render(
      <FilterChipRow
        ariaLabel="Controlled filters"
        moreOpen={false}
        onMoreOpenChange={onChange}
        moreFilters={<p>Extra controls</p>}
      >
        <FilterChip label="All" active onClick={() => undefined} />
      </FilterChipRow>,
    );

    expect(screen.queryByText('Extra controls')).toBeNull();
    await userEvent.click(screen.getByRole('button', { name: /More filters/ }));
    expect(onChange).toHaveBeenCalledWith(true);

    rerender(
      <FilterChipRow
        ariaLabel="Controlled filters"
        moreOpen
        onMoreOpenChange={onChange}
        moreFilters={<p>Extra controls</p>}
      >
        <FilterChip label="All" active onClick={() => undefined} />
      </FilterChipRow>,
    );
    expect(screen.getByText('Extra controls')).toBeTruthy();
  });
});
