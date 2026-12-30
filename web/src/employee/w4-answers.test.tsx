// @vitest-environment jsdom
// Two places people stopped on the W-4 (round 2: H3, AE2, M3): Step 2 with a spouse who
// doesn't work, and an old address while their new one waits for approval.
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { EmployeeProfile } from './contracts';
import { StepFields } from './w4-standalone-fields';
import { W4_STEPS, type W4Copy, type W4DraftState, type W4Entries, type W4Step } from './w4-contracts';
import { W4FormScreen } from './w4-form';

const { useReadySession, useEmployeeData, confirmW4, signW4 } = vi.hoisted(() => ({
  useReadySession: vi.fn(), useEmployeeData: vi.fn(), confirmW4: vi.fn(), signW4: vi.fn(),
}));
vi.mock('./contexts', async (importOriginal) => ({
  ...await importOriginal<typeof import('./contexts')>(),
  useReadySession,
  useEmployeeAuth: () => ({ stepUp: (attempt: () => Promise<unknown>) => attempt() }),
}));
vi.mock('./useEmployeeData', async (importOriginal) => ({ ...await importOriginal<typeof import('./useEmployeeData')>(), useEmployeeData }));

afterEach(() => { cleanup(); vi.clearAllMocks(); });

const copy = (year: number): W4Copy => JSON.parse(readFileSync(resolve(process.cwd(), `../api/lib/assets/irs_form_w4_${year}_text.json`), 'utf8')) as W4Copy;

const ON_FILE = { address_line1: '100 Example Rd', address_line2: null, city: 'Tamuning', state: 'GU', zip: '96913' };
const entries = (over: W4Entries = {}): W4Entries => ({
  first_name: 'Tala', last_name: 'Example', ...ON_FILE, nonresident_alien: false, exempt_intent: false, filing_status: 'married', withholding_exempt: false, ...over,
});
const ALL_STEPS: W4Step[] = [...W4_STEPS];

function draftState(steps: W4Step[], values = entries()): W4DraftState {
  const review = { entries: values, ssn_last4: '1010', payload_sha256: 'a'.repeat(64) };
  return {
    legal_name: 'Tala Example', ssn_on_file: true, suggested_entries: values,
    editions: [{ year: 2027, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: copy(2027) }],
    draft: steps.length === 0 ? null : { id: '1', year: 2027, entries: values, steps, ssn_verified: true, ...(steps.length === 7 ? { review } : steps.length === 6 ? { preview: review } : {}) },
  };
}

const waiting = (over: Partial<EmployeeProfile> = {}): Partial<EmployeeProfile> => ({
  addressRequest: { id: '8', status: 'pending', requested: { line1: '12 Sample Road', line2: '', city: 'Dededo', state: 'GU', zip: '96929' }, submittedAt: '2026-12-29', decidedAt: null, decisionNote: null },
  otherRequest: null, ...over,
});

function open(draft: W4DraftState, profile: Partial<EmployeeProfile> | null = null): void {
  confirmW4.mockResolvedValue({ review: draft.draft?.review, ceremony: { id: '1', text: 'I declare.', digest: 'b' }, legal_name: 'Tala Example' });
  useReadySession.mockReturnValue({
    api: { w4Draft: vi.fn().mockResolvedValue(draft), confirmW4, signW4 },
    state: { link: { id: 'link-1', companyName: 'Harbor Finch Kitchen' }, info: { workerType: 'w2', features: { withholding: true, w4Drafts: true, profileRequests: profile !== null } } },
    readOnly: false, memory: new Map(), reportError: vi.fn(),
  });
  useEmployeeData.mockImplementation((key: string | null) => ({
    state: key === 'profile' ? { status: 'ready', data: profile } : key === 'help-contacts' ? { status: 'ready', data: [] } : { status: 'loading' },
    reload: vi.fn(), update: vi.fn(),
  }));
  render(<MemoryRouter><W4FormScreen /></MemoryRouter>);
}

describe('Step 2, for someone whose spouse doesn\'t work', () => {
  const PLAIN = 'Step 2 is only for people who have more than one job at the same time, or who are married filing jointly and their spouse also works. If that isn’t you, leave it blank and go on.';
  const NRA = 'Step 2 is only for people who have more than one job at the same time. If this is your only job, don’t check the box.';

  it.each([2026, 2027])('says who it is for above the %i form\'s own words, which stay as the IRS wrote them', (year) => {
    render(<StepFields screen="jobs" year={year} copy={copy(year)} entries={entries()} setEntry={vi.fn()} />);
    const text = document.body.textContent ?? '';
    const { jobs } = copy(year);
    // The line says only what the form's own sentence does.
    expect(jobs.intro).toContain('(1) hold more than one job at a time, or (2) are married filing jointly and your spouse also works');
    expect(text.indexOf(PLAIN)).toBeGreaterThanOrEqual(0);
    expect(text.indexOf(PLAIN)).toBeLessThan(text.indexOf(jobs.intro));
    for (const official of [jobs.intro, jobs.a, jobs.b, jobs.c, jobs.end]) expect(text).toContain(official);
  });

  it('says it in the employee app too, once', async () => {
    open(draftState(['identity', 'filing']));
    const form = await screen.findByRole('form', { name: /Step 2/ });
    expect(within(form).getAllByText(PLAIN)).toHaveLength(1);
    expect(form.textContent).toContain(copy(2027).jobs.intro);
  });

  it('never mentions a spouse to a nonresident alien (Notice 1392)', async () => {
    open(draftState(['identity', 'filing'], entries({ nonresident_alien: true, filing_status: 'single' })));
    const form = await screen.findByRole('form', { name: /Step 2/ });
    expect(within(form).getByText(NRA)).toBeTruthy();
    expect(within(form).queryByText(PLAIN)).toBeNull();
    expect(form.textContent).toContain('Step 2 is for your own jobs only, not a spouse’s job.');
  });

  it('leaves the line out for someone claiming exemption, whose entries are blank', () => {
    render(<StepFields screen="jobs" year={2027} copy={copy(2027)} entries={entries({ exempt_intent: true })} setEntry={vi.fn()} />);
    expect(screen.queryByText(PLAIN)).toBeNull();
  });
});

describe('the W-4 address while a new home address waits', () => {
  it('says to check it on page 1, and leaves the fields to them', async () => {
    open(draftState([]), waiting());
    const note = await screen.findByTestId('w4-address-waiting');
    expect(note.textContent).toContain('still waiting for approval, so check the address below. If this form should have a different one, change it here. That changes this form only.');
    const street = screen.getByLabelText<HTMLInputElement>('Mailing address');
    expect(street.value).toBe('100 Example Rd');
    fireEvent.change(street, { target: { value: '12 Sample Road' } });
    expect(street.value).toBe('12 Sample Road');
    // It doesn't come and go while they type.
    expect(screen.getByTestId('w4-address-waiting')).toBeTruthy();
  });

  it('never calls a saved draft\'s own address the one on file', async () => {
    const typed = entries({ address_line1: '7 Third Lane', city: 'Yigo', zip: '96929' });
    const draft = draftState(['identity'], typed);
    open(draft, waiting());
    fireEvent.click(await screen.findByRole('button', { name: 'Back' }));
    expect(screen.getByLabelText<HTMLInputElement>('Mailing address').value).toBe('7 Third Lane');
    const note = screen.getByTestId('w4-address-waiting').textContent;
    expect(note).toContain('check the address below');
    expect(note).not.toMatch(/on file|starts with/);
  });

  it('says so beside the address at signing, with a way back to change it, and signs exactly what was confirmed', async () => {
    const draft = draftState(ALL_STEPS);
    open(draft, waiting());
    fireEvent.click(await screen.findByRole('button', { name: 'Confirm it’s you' }));
    const note = await screen.findByTestId('w4-address-waiting');
    expect(note.closest('dd')?.textContent).toContain('100 Example Rd, Tamuning, GU, 96913');
    signW4.mockReturnValue(new Promise(() => {}));
    fireEvent.change(screen.getByLabelText('Type your full legal name'), { target: { value: 'Tala Example' } });
    fireEvent.submit(screen.getByRole('form', { name: 'Sign your W-4' }));
    expect(signW4).toHaveBeenCalledTimes(1);
    expect(signW4.mock.calls[0][1].w4_entries).toEqual(draft.draft?.review?.entries);
  });

  it('goes back to page 1 from the signing page', async () => {
    open(draftState(ALL_STEPS), waiting());
    fireEvent.click(await screen.findByRole('button', { name: 'Confirm it’s you' }));
    fireEvent.click(await screen.findByRole('button', { name: 'Change the address on this form' }));
    expect((await screen.findByLabelText<HTMLInputElement>('Mailing address')).value).toBe('100 Example Rd');
    expect(signW4).not.toHaveBeenCalled();
  });

  it('says nothing once the form has the new address, or when none is waiting', async () => {
    const typed = entries({ address_line1: ' 12  sample road', address_line2: '', city: 'Dededo', zip: '96929' });
    open(draftState(ALL_STEPS.slice(0, 6), typed), waiting());
    expect(await screen.findByRole('heading', { level: 1, name: 'Review your W-4' })).toBeTruthy();
    expect(screen.queryByTestId('w4-address-waiting')).toBeNull();
    cleanup();
    open(draftState([]), waiting({ addressRequest: null }));
    expect(await screen.findByLabelText('Mailing address')).toBeTruthy();
    expect(screen.queryByTestId('w4-address-waiting')).toBeNull();
  });

  it('also says so when a manager asked for the change, without what it was', async () => {
    open(draftState([]), waiting({ addressRequest: null, otherRequest: { from: 'manager', address: true, sentOn: '2026-12-28' } }));
    expect((await screen.findByTestId('w4-address-waiting')).textContent).not.toMatch(/manager|Sample/);
  });
});
