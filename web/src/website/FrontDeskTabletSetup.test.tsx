// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { FrontDeskTabletSetup } from './FrontDeskTabletSetup';
import { FRONT_DESK_CODE_KEY, normalizeFrontDeskCode, readFrontDeskCode } from './front-desk-code';
import { clearIntakeStorage } from './tax-intake-draft';

const colors = { primary: '#1d4ed8', onPrimary: '#ffffff' } as Parameters<typeof FrontDeskTabletSetup>[0]['colors'];

beforeEach(() => localStorage.clear());
afterEach(cleanup);

describe('front-desk tablet code (#1531)', () => {
  it('accepts a pasted code without surrounding spaces, and refuses blank or spaced text', () => {
    expect(normalizeFrontDeskCode('  abc--def \n')).toBe('abc--def');
    expect(normalizeFrontDeskCode('   ')).toBeNull();
    expect(normalizeFrontDeskCode('abc def')).toBeNull();
    expect(normalizeFrontDeskCode('a'.repeat(1025))).toBeNull();
  });

  it('saves a pasted code on this tablet, keeps it when an intake clears itself, and removes it on request', () => {
    render(<FrontDeskTabletSetup colors={colors} />);
    expect(screen.getByText('Office staff: set up this tablet')).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: 'Save tablet code' }));
    expect(screen.getByText(/Paste the whole tablet code/)).toBeTruthy();
    expect(readFrontDeskCode()).toBeNull();

    fireEvent.change(screen.getByLabelText('Tablet code'), { target: { value: ' tablet-code--sig ' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save tablet code' }));
    expect(localStorage.getItem(FRONT_DESK_CODE_KEY)).toBe('tablet-code--sig');
    expect(screen.getByRole('status').textContent).toContain('set up for front-desk intake');
    expect(screen.queryByDisplayValue('tablet-code--sig')).toBeNull();

    // Starting the next person clears the intake, never the tablet's setup.
    clearIntakeStorage();
    expect(readFrontDeskCode()).toBe('tablet-code--sig');

    fireEvent.click(screen.getByRole('button', { name: 'Remove tablet code' }));
    expect(readFrontDeskCode()).toBeNull();
    expect(screen.getByLabelText('Tablet code')).toBeTruthy();
  });
});
