// @vitest-environment jsdom
// Sign-in & security says who to ask about a lost phone: a 1099 contractor has no manager there
// (review 2, point 7). Fictional company only.
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it } from 'vitest';
import { brandFrom } from './brand';
import { BrandContext, EmployeeAuthContext, type EmployeeAuthValue } from './contexts';
import { SECURITY_PATH, securityLinkState } from './routing';
import { SecurityScreen } from './security';

afterEach(cleanup);

function renderSecurity(contractor: boolean) {
  const auth = {
    AccountSecurityPanel: ({ recovery }: { recovery?: string }) => <p data-testid="recovery">{recovery}</p>,
  } as unknown as EmployeeAuthValue;
  return render(
    <EmployeeAuthContext.Provider value={auth}>
      <BrandContext.Provider value={brandFrom({ name: 'Harbor Finch Kitchen' } as Parameters<typeof brandFrom>[0])}>
        <MemoryRouter initialEntries={[{ pathname: SECURITY_PATH, state: securityLinkState(contractor) }]}>
          <SecurityScreen />
        </MemoryRouter>
      </BrandContext.Provider>
    </EmployeeAuthContext.Provider>,
  );
}

describe('Sign-in & security', () => {
  it('asks a contractor to contact the company, not a manager', () => {
    renderSecurity(true);
    expect(screen.getByTestId('recovery').textContent).toBe('Lost your phone? Use a backup code or ask Harbor Finch Kitchen.');
  });

  it('keeps the company name and a way back at the top, like the rest of the app', () => {
    renderSecurity(false);
    expect(screen.getByText('Harbor Finch Kitchen')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Back' }).getAttribute('href')).toBe('/');
  });

  it('keeps "your manager" for an employee', () => {
    renderSecurity(false);
    expect(screen.getByTestId('recovery').textContent).toBe('Lost your phone? Use a backup code or ask your manager at Harbor Finch Kitchen.');
  });
});
