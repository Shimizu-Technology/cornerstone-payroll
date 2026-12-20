// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it } from 'vitest';
import { EmpButton, EmpButtonLink } from './ui';

afterEach(cleanup);

const css = readFileSync(resolve(__dirname, 'employee.css'), 'utf8');
const assistedW4Css = readFileSync(resolve(__dirname, '../pages/assisted-w4.css'), 'utf8');

/** The declarations of the first rule whose selector list is exactly `selector`. */
function rule(source: string, selector: string): string {
  const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, '\\$&').replace(/\s+/g, '\\s*');
  const match = source.match(new RegExp(`(?:^|\\n)${escaped}\\s*\\{([^}]*)\\}`));
  if (!match) throw new Error(`No rule for ${selector}`);
  return match[1];
}

it('keeps the default button classes unchanged, so the assisted W-4 page that restyles .emp-btn is unaffected', () => {
  render(<EmpButton variant="secondary">Use amount</EmpButton>);
  expect(screen.getByRole('button', { name: 'Use amount' }).className).toBe('emp-btn emp-btn-secondary');
  // assisted-w4.css only restyles the base and secondary classes, never the new size or detail ones.
  expect(assistedW4Css).not.toMatch(/emp-btn-(sm|detail)/);
});

it('adds the sm size and the detail shape as classes, on buttons and button links alike', () => {
  render(
    <MemoryRouter>
      <EmpButton size="sm" variant="secondary">Try again</EmpButton>
      <EmpButton detail block variant="secondary">Lunch</EmpButton>
      <EmpButtonLink to="/pay" size="sm" detail variant="quiet">Pay stubs</EmpButtonLink>
    </MemoryRouter>,
  );
  expect(screen.getByRole('button', { name: 'Try again' }).className).toBe('emp-btn emp-btn-secondary emp-btn-sm');
  expect(screen.getByRole('button', { name: 'Lunch' }).className).toBe('emp-btn emp-btn-secondary emp-btn-detail emp-btn-block');
  const link = screen.getByRole('link', { name: 'Pay stubs' });
  expect(link.className).toBe('emp-btn emp-btn-quiet emp-btn-sm emp-btn-detail');
  expect(link.getAttribute('href')).toBe('/pay');
});

it('sizes buttons from the shared tokens: md 52px, sm 44px, with .emp-btn-small kept as an alias of sm', () => {
  const base = rule(css, '.emp-btn');
  expect(base).toContain('min-height: var(--ui-control-lg)');
  // Never wider than its container, and a label that doesn't fit wraps instead of clipping.
  expect(base).toContain('max-width: 100%');
  expect(base).toContain('text-wrap: balance');
  expect(base).not.toContain('white-space: nowrap');
  // Vertical padding, so a label never sits on the outline.
  expect(base).toMatch(/padding:\s*8px 24px/);
  expect(rule(css, '.emp-btn-sm,\n.emp-btn-small')).toContain('min-height: var(--ui-control-md)');
});

it('gives a detail button 12px+ of vertical padding, left alignment and 14–16px corners instead of a pill', () => {
  const detail = rule(css, '.emp-btn-detail');
  expect(detail).toMatch(/padding:\s*12px 18px/);
  expect(detail).toContain('justify-content: flex-start');
  expect(detail).toContain('text-align: left');
  expect(detail).toContain('text-wrap: pretty');
  expect(detail).toContain('border-radius: var(--ui-radius-lg)');
  // The older .emp-btn-small alias gets the same small detail shape.
  expect(rule(css, '.emp-btn-detail.emp-btn-sm,\n.emp-btn-detail.emp-btn-small')).toMatch(/border-radius:\s*14px/);
});
