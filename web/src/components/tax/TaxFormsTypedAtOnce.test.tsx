// @vitest-environment jsdom

import { useLayoutEffect, type ReactElement, type ReactNode } from 'react';
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import type { TaxClientDetail, TaxReturnDetail } from '@/services/tax-practice';
import { TaxClientFormDialog } from './TaxClientFormDialog';
import { TaxPracticeContextProvider } from './TaxPracticeContext';
import { TaxReturnFormDialog } from './TaxReturnFormDialog';

vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 3, role: 'org_admin', organization_modules: [], capabilities: [] } }) }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'employee' as const };
const none = () => undefined;

/** Types the moment its children are on the page, before React runs anything it put off until after showing them. */
function TypesAtOnce({ field, value, children }: { field: string; value: string; children: ReactNode }): ReactElement {
  useLayoutEffect(() => {
    fireEvent.change(screen.getByRole('textbox', { name: field }), { target: { value } });
  }, [field, value]);
  return <>{children}</>;
}

function show(field: string, value: string, form: ReactElement): HTMLInputElement {
  render(
    <MemoryRouter>
      <TaxPracticeContextProvider value={context}><TypesAtOnce field={field} value={value}>{form}</TypesAtOnce></TaxPracticeContextProvider>
    </MemoryRouter>,
  );
  return screen.getByRole<HTMLInputElement>('textbox', { name: field });
}

afterEach(cleanup);

it('keeps what is typed in a letter as its form appears', () => {
  const letter = {
    id: 71, tax_client_id: 5, client_display_name: 'Sample Taxpayer', tax_year: 2026, return_type: 'notice', form_type: 'The original subject',
    jurisdiction: 'federal', agency_name: 'Social Security', priority: 'normal', edit_fields: { letter_subject: 'The original subject', return_type: 'notice' },
  } as unknown as TaxReturnDetail;
  const subject = show('What the letter is about', 'My correction', <TaxReturnFormDialog open taxReturn={letter} onClose={none} onSaved={none} />);
  expect(subject.value).toBe('My correction');
});

it('keeps what is typed in a client as its form appears', () => {
  const client = { id: 5, client_type: 'individual', first_name: 'Sample', last_name: 'Taxpayer' } as unknown as TaxClientDetail;
  const name = show('First name', 'Corrected', <TaxClientFormDialog open client={client} onClose={none} onSaved={none} />);
  expect(name.value).toBe('Corrected');
});
