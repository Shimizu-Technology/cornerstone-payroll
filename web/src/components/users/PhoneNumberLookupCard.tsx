import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Phone, Search } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { ApiError } from '@/services/api';
import {
  lookupPhoneNumber,
  type PhoneNumberLookupMatch,
  type PhoneNumberLookupResult,
} from '@/services/two-step-reset';
import type { User } from '@/types';

interface PhoneNumberLookupCardProps {
  users: User[];
  onResetTwoStep: (user: User) => void;
}

function errorText(err: unknown): string {
  if (err instanceof ApiError && err.data && typeof err.data === 'object') {
    const raw = (err.data as { error?: unknown }).error;
    if (typeof raw === 'string' && raw.trim()) return raw;
  }
  return err instanceof Error && err.message ? err.message : "Couldn't check that phone number. Try again.";
}

/**
 * Staff-only tool for org/platform admins to find which sign-in holds a phone
 * number in Clerk (for example, when another login is blocked from using it for
 * text codes). Employees never see this or whose login holds a number.
 */
export function PhoneNumberLookupCard({ users, onResetTwoStep }: PhoneNumberLookupCardProps): ReactElement {
  const [phoneInput, setPhoneInput] = useState('');
  const [searching, setSearching] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [result, setResult] = useState<PhoneNumberLookupResult | null>(null);
  const openedFromPerson = window.location.hash === '#sign-in-help';
  const summaryRef = useRef<HTMLElement>(null);
  useEffect(() => {
    if (openedFromPerson) summaryRef.current?.focus();
  }, [openedFromPerson]);

  const handleSubmit = async (event: FormEvent<HTMLFormElement>): Promise<void> => {
    event.preventDefault();
    if (searching) return;
    const trimmed = phoneInput.trim();
    if (!trimmed) {
      setError('Enter a phone number to check.');
      setResult(null);
      return;
    }
    setSearching(true);
    setError(null);
    try {
      const response = await lookupPhoneNumber(trimmed);
      setResult(response.data);
    } catch (caught) {
      setResult(null);
      setError(errorText(caught));
    } finally {
      setSearching(false);
    }
  };

  const openResetFor = (match: PhoneNumberLookupMatch): void => {
    if (!match.id) return;
    const existing = users.find((candidate) => candidate.id === match.id);
    if (existing) {
      onResetTwoStep(existing);
      return;
    }
    onResetTwoStep({
      id: match.id,
      email: match.email ?? '',
      name: match.name ?? match.email ?? `User #${match.id}`,
      role: (match.role as User['role']) ?? 'employee',
      active: match.active ?? true,
      can_reset_two_step: match.can_reset_two_step,
      created_at: '',
      updated_at: '',
    });
  };

  return (
    <details id="sign-in-help" open={openedFromPerson || undefined} className="mb-6 rounded-xl border border-neutral-200 bg-white p-4 shadow-sm">
      <summary ref={summaryRef} className="flex min-h-11 cursor-pointer list-none items-center justify-between gap-3 text-sm font-semibold text-neutral-900 marker:hidden focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
        <span className="flex items-center gap-2">
          <Phone className="h-4 w-4 shrink-0 text-primary-600" aria-hidden="true" />
          Find which login holds a phone number
        </span>
        <span className="text-xs font-normal text-neutral-500">Two-step sign-in helper</span>
      </summary>
      <div className="mt-3 space-y-3 border-t border-neutral-100 pt-3">
        <p className="text-sm text-neutral-600">
          Each phone number can be used on only one login. Search here to see which account holds it, then reset
          two-step sign-in on that account to free the number.
        </p>
        <form onSubmit={(event) => { void handleSubmit(event); }} className="flex flex-col gap-2 sm:flex-row sm:items-end">
          <div className="min-w-0 flex-1">
            <Input
              label="Phone number"
              type="tel"
              placeholder="e.g. 671-555-0108 or +16715550108"
              value={phoneInput}
              disabled={searching}
              onChange={(event) => {
                setPhoneInput(event.target.value);
                setError(null);
              }}
            />
          </div>
          <Button type="submit" variant="outline" className="min-h-11 sm:min-h-10" disabled={searching}>
            <Search className="mr-1.5 h-4 w-4" aria-hidden="true" />
            {searching ? 'Checking…' : 'Find login'}
          </Button>
        </form>
        {error && <p role="alert" className="text-sm text-danger-700">{error}</p>}
        {result && (
          <div role="status" className="space-y-2 rounded-lg border border-neutral-200 bg-neutral-50 p-3 text-sm">
            {result.matches.length === 0 ? (
              <p className="text-neutral-700">
                No login currently holds <span className="font-mono font-medium">{result.phone_number}</span>.
              </p>
            ) : (
              <>
                <p className="font-medium text-neutral-900">
                  Logins holding <span className="font-mono">{result.phone_number}</span>:
                </p>
                <ul className="space-y-2">
                  {result.matches.map((match, index) => (
                    <li
                      key={match.id ?? match.email ?? `outside-${index}`}
                      className="flex flex-wrap items-center justify-between gap-2 rounded-md border border-neutral-200 bg-white px-3 py-2"
                    >
                      {match.outside_scope ? (
                        <p className="text-neutral-700">
                          Used by another sign-in outside the users you manage.
                        </p>
                      ) : (
                        <>
                          <div className="min-w-0">
                            <p className="font-medium text-neutral-900 break-words">
                              {match.name || match.email || 'Unnamed login'}
                              {match.email && match.name && (
                                <span className="ml-1.5 font-normal text-neutral-600">({match.email})</span>
                              )}
                            </p>
                            <p className="text-xs text-neutral-600">
                              {match.in_payroll ? `${match.role ?? 'user'}` : 'Found in sign-in service (not linked in Payroll)'}
                              {' · '}
                              {match.reserved_for_second_factor
                                ? 'Text codes currently on'
                                : 'Text codes off, phone still attached'}
                            </p>
                          </div>
                          {match.in_payroll && match.can_reset_two_step && (
                            <Button
                              type="button"
                              size="sm"
                              variant="outline"
                              onClick={() => openResetFor(match)}
                            >
                              Reset two-step sign-in
                            </Button>
                          )}
                        </>
                      )}
                    </li>
                  ))}
                </ul>
              </>
            )}
          </div>
        )}
      </div>
    </details>
  );
}
