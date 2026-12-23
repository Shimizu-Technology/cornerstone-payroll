// @vitest-environment jsdom
// A printed sign-up sheet tells each person what sign-up will ask for: a
// business contractor its EIN, everyone else date of birth and SSN last 4.
// Following the wrong one would use up tries and lock the invite.
import { cleanup, render, screen, within } from '@testing-library/react';
import { afterEach, describe, expect, it } from 'vitest';
import type { PrintedInvite } from '@/services/employee-app-rollout-api';
import { PrintedInvites } from './PrintedInvites';

const invite = (overrides: Partial<PrintedInvite>): PrintedInvite => ({
  name: 'Sample Person', code: 'ACDEFGHJKM', url: 'https://example.test/activate', expires_at: '2027-01-05T09:00:00Z', ...overrides,
});

afterEach(cleanup);

describe('PrintedInvites', () => {
  it('asks a business for its EIN and a person for date of birth and SSN last 4', () => {
    render(<PrintedInvites companyName="Example Studio" onClose={() => {}} invites={[
      invite({ name: 'Harbor Design LLC', code: 'BCDEFGHJKM', identity_check: 'ein' }),
      invite({ name: 'Avery Synthetic', code: 'CDEFGHJKMN', identity_check: 'dob_ssn' }),
      invite({ name: 'Older Response', code: 'DEFGHJKMNP' }),
    ]} />);

    const sheets = screen.getAllByRole('article');
    const business = within(sheets[0]);
    expect(business.getByText(/Have your business's 9-digit EIN ready/)).toBeTruthy();
    expect(business.getByText('Signing up for a business? Use its EIN instead')).toBeTruthy();
    expect(business.queryByText(/Social Security/)).toBeNull();

    for (const sheet of sheets.slice(1)) {
      expect(within(sheet).getByText('Have your date of birth and the last four digits of your Social Security number ready.')).toBeTruthy();
      expect(within(sheet).queryByText(/EIN/)).toBeNull();
    }
  });
});
