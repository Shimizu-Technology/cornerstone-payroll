// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxOnlyEntry } from './TaxOnlyEntry';

const mocks = vi.hoisted(() => ({ user: { role: 'tax_only', tax_staff: true, tax_workspace_active: false }, context: vi.fn() }));

vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: mocks.user }) }));
vi.mock('@/components/auth/TaxOnlyAccessNotice', () => ({ TaxOnlyAccessNotice: () => <p>Tax-only notice</p> }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: { context: mocks.context } }));

beforeEach(() => {
  mocks.context.mockReset();
  mocks.user = { role: 'tax_only', tax_staff: true, tax_workspace_active: false };
});
afterEach(cleanup);

describe('Tax-only landing', () => {
  it('keeps a live Tax-only login on the existing notice while the workspace is off, without asking Tax', () => {
    render(<TaxOnlyEntry workspace={<p>Tax workspace</p>} />);
    expect(screen.getByText('Tax-only notice')).toBeTruthy();
    expect(screen.queryByText('Tax workspace')).toBeNull();
    expect(mocks.context).not.toHaveBeenCalled();
  });

  it('keeps the notice without a Tax grant even when the workspace is on', () => {
    mocks.user = { role: 'tax_only', tax_staff: false, tax_workspace_active: true };
    render(<TaxOnlyEntry workspace={<p>Tax workspace</p>} />);
    expect(screen.getByText('Tax-only notice')).toBeTruthy();
  });

  it('opens Tax Practice with a grant once the workspace is on', () => {
    mocks.user = { role: 'tax_only', tax_staff: true, tax_workspace_active: true };
    render(<TaxOnlyEntry workspace={<p>Tax workspace</p>} />);
    expect(screen.getByText('Tax workspace')).toBeTruthy();
    expect(screen.queryByText('Tax-only notice')).toBeNull();
  });
});
