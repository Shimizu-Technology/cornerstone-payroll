/** @vitest-environment node */
import { describe, expect, it } from 'vitest';
import {
  parseClockBreakOptions, parseClockException, parseLunchReport, parseReportableLunches, parseContext, parseHelpContacts, parseProfile, parseStatementDetail, parseStatementPage, parseStatementSummary, parseTaxForms, signUpUrlFrom,
} from './contracts';
import { addressLines, comparisonLine, formatHours, formatMoney, paymentStatus } from './format';
import { birthDate, normalizeCode } from './signupState';

// EmployeePayStatements::Presenter#summary, as served to AIRE today (fictional values).
const summary = {
  id: 901,
  pay_period: { start_date: '2026-11-01', end_date: '2026-11-14', pay_date: '2026-11-20', run_purpose: 'regular' },
  check_date: '2026-11-20',
  gross_pay: '612.50',
  net_pay: '534.18',
  total_hours: '38.50',
  payment: { method: 'direct_deposit', status: 'pending', issued_on: null, check_number_last4: null },
  has_source_entries: false,
};

describe('employee API contracts', () => {
  it('reads an empty context as everything off', () => {
    expect(parseContext(null)).toEqual({
      firstName: null, status: 'active', workerType: 'w2', formerAccessUntil: null, nextPayday: null, nextPaydayExpected: false, w2Delivery: null, demo: false,
      features: { stubs: false, taxForms: false, profileRequests: false, deliveryConsent: false },
    });
  });

  it('reads the served context shape', () => {
    const info = parseContext({
      first_name: 'Tala', status: 'former', former_access_until: '2028-03-01', next_payday: '2026-12-04', w2_delivery: 'handed_out',
      features: { stubs: true, tax_forms: true, profile_requests: false },
    });
    expect(info).toMatchObject({ firstName: 'Tala', status: 'former', w2Delivery: 'handed_out', features: { stubs: true, taxForms: true, profileRequests: false } });
    expect(parseContext({ w2_delivery: 'carrier pigeon' }).w2Delivery).toBeNull();
    // A contractor; anything but "1099" reads as W-2.
    expect(parseContext({ worker_type: '1099' }).workerType).toBe('1099');
    expect(parseContext({ worker_type: 'contractor' }).workerType).toBe('w2');
    // Only a literal true marks the payday as the schedule's expected one.
    expect(parseContext({ next_payday: '2026-12-24', next_payday_expected: true })).toMatchObject({ nextPayday: '2026-12-24', nextPaydayExpected: true });
    expect(parseContext({ next_payday: '2026-12-24', next_payday_expected: 'yes' }).nextPaydayExpected).toBe(false);
  });

  it('keeps only a safe supervisor workspace link (#874)', () => {
    expect(parseContext({ supervisor_workspace_url: 'https://payroll.example.test/supervisor' }).supervisorWorkspaceUrl)
      .toBe('https://payroll.example.test/supervisor');
    expect(parseContext({ supervisor_workspace_url: 'javascript:alert(1)' })).not.toHaveProperty('supervisorWorkspaceUrl');
    expect(parseContext({ supervisor_workspace_url: 'http://evil.example/supervisor' })).not.toHaveProperty('supervisorWorkspaceUrl');
    expect(parseContext({})).not.toHaveProperty('supervisorWorkspaceUrl');
  });

  it('offers email-to-self only when the server says so (#880)', () => {
    expect(parseContext({ features: { statement_email: true } }).features.statementEmail).toBe(true);
    expect(parseContext({ features: { statement_email: 'yes' } }).features).not.toHaveProperty('statementEmail');
    expect(parseContext({}).features).not.toHaveProperty('statementEmail');
  });

  it('offers time off only when the server says so (#878)', () => {
    expect(parseContext({ features: { phone_clock: true, leave_requests: true } }).features.leaveRequests).toBe(true);
    expect(parseContext({ features: { phone_clock: true } }).features).not.toHaveProperty('leaveRequests');
    expect(parseContext({ features: { leave_requests: 'yes' } }).features).not.toHaveProperty('leaveRequests');
  });

  it('reads the AIRE presenter summary and QuickBooks rows into one list', () => {
    const page = parseStatementPage({
      statements: [
        summary,
        { id: 'qb_77', source: 'quickbooks', pay_date: '2026-08-14', period_start: '2026-08-01', period_end: '2026-08-14', gross_pay: 600, net_pay: '520.00', hours_total: '80.00', original_pdf: true },
        { id: 'bad id!', check_date: '2026-01-01' },
        { id: 5 },
      ],
      years: [2026, 2025, 'x'],
      next_page: 2,
    });
    expect(page.years).toEqual([2026, 2025]);
    expect(page.nextPage).toBe(2);
    expect(page.statements).toHaveLength(2);
    expect(page.statements[0]).toMatchObject({ id: '901', source: 'payroll', payDate: '2026-11-20', runPurpose: 'regular', netPay: '534.18', totalHours: '38.50', pdfAvailable: true, originalPdf: false });
    expect(page.statements[1]).toMatchObject({ id: 'qb_77', source: 'quickbooks', payDate: '2026-08-14', grossPay: '600.00', totalHours: '80.00', pdfAvailable: false, originalPdf: true });
  });

  it('reads the AIRE presenter detail', () => {
    const detail = parseStatementDetail({
      ...summary,
      earnings: [{ label: 'Regular', hours: '38.50', rate: '15.00', pay_basis: 'hourly', amount: '577.50', ytd: '12000.00', kind: 'regular' }, { label: '', amount: '1' }],
      taxes: [{ label: 'Federal/Guam Income Tax', amount: '20.00', ytd: '400.00' }],
      deductions: [],
      other_pay: [],
      ytd: { gross: '13000.00', net: '11000.00' },
    });
    expect(detail?.earnings).toEqual([{ label: 'Regular', hours: '38.50', rate: '15.00', amount: '577.50', ytd: '12000.00', kind: 'regular', payBasis: null }]);
    expect(detail?.ytdNet).toBe('11000.00');
    expect(detail?.taxes).toEqual([{ label: 'Federal/Guam Income Tax', amount: '20.00', ytd: '400.00', kind: null, displayLabel: null }]);
    expect(detail?.earlierVersions).toEqual([]);
    expect(parseStatementDetail({})).toBeNull();
  });

  it('reads tax kinds and earlier versions from the employee presenter', () => {
    const detail = parseStatementDetail({
      ...summary,
      taxes: [
        { label: 'Federal/Guam Income Tax', amount: '20.00', ytd: null, kind: 'guam_income_tax', display_label: 'Guam income tax' },
        { label: 'Territory surcharge', amount: '1.00', ytd: null, kind: 'something_new', display_label: 'Territory surcharge' },
      ],
      earlier_versions: [
        { id: '880', status: 'replaced', corrected: true, posted_at: '2026-11-20T08:00:00Z', payment_line: 'Check #4012' },
        { id: '881', status: 'withdrawn', posted_at: '2026-11-21T08:00:00Z', payment_line: null },
        { id: 'bad id!', status: 'replaced' },
        { id: '879', status: 'replaced', posted_at: 'not a time' },
      ],
    });
    expect(detail?.taxes.map((tax) => [tax.kind, tax.displayLabel])).toEqual([
      ['guam_income_tax', 'Guam income tax'], [null, 'Territory surcharge'],
    ]);
    expect(detail?.earlierVersions).toEqual([
      { id: '880', status: 'replaced', corrected: true, ytdChanged: false, postedAt: '2026-11-20T08:00:00Z', paymentLine: 'Check #4012' },
      { id: '879', status: 'replaced', corrected: false, ytdChanged: false, postedAt: null, paymentLine: null },
    ]);
  });

  it('keeps a QuickBooks check\'s payment status unknown instead of pending', () => {
    const row = parseStatementSummary({ id: 'qb-77', source: 'quickbooks', pay_date: '2026-08-14',
      payment: { method: 'paper_check', status: null, issued_on: null, check_number_last4: '1088' } });
    expect(row?.payment).toEqual({ method: 'paper_check', status: null, issuedOn: null, checkNumberLast4: '1088' });
    expect(row && paymentStatus(row.payment)).toBeNull();
  });

  it('reads tax forms, Help contacts and the profile defensively', () => {
    expect(parseTaxForms({ tax_forms: [
      { id: '5', tax_year: 2027, kind: 'w2gu', status: 'posted', corrected: true, posted_at: '2028-01-20T00:00:00Z', pdf_available: true, available_through: '2028-10-15',
        amounts: { box1: '48024.00', box2: '3582.78', box4: 'n/a', box9: '1.00', ssn: '123-45-6789' } },
      { id: 3, tax_year: 2026, kind: 'w2gu', status: 'withdrawn', pdf_available: false, amounts: { box1: '1.00' } },
      { id: 4, tax_year: 2026, kind: '1099', status: 'posted' },
      { id: 6, tax_year: 2026, kind: 'w2gu', status: 'replaced' },
      { id: 7, tax_year: 2026, status: 'posted' },
      { id: 8, tax_year: 2026, kind: 'form_1099_nec', status: 'posted', corrected: false, amounts: { box4: '10.00' } },
    ] }))
      .toEqual([
        // Only money boxes the app knows; never any other field, and none without Box 1 or on a withdrawn copy.
        { id: '5', taxYear: 2027, kind: 'w2gu', status: 'posted', corrected: true, amounts: { box1: '48024.00', box2: '3582.78' } },
        { id: '3', taxYear: 2026, kind: 'w2gu', status: 'withdrawn', corrected: false, amounts: null },
        { id: '8', taxYear: 2026, kind: 'form_1099_nec', status: 'posted', corrected: false, amounts: null },
      ]);
    expect(parseHelpContacts({ help_contacts: [{ name: 'Rina Calvo', role: 'Manager', phone: '671-555-0100', email: null, text_ok: true }, { name: 'No way to reach', phone: null, email: null }] }))
      .toEqual([{ name: 'Rina Calvo', role: 'Manager', phone: '671-555-0100', email: null, textOk: true }]);
    // Phones and emails become tel:, sms: and mailto: links, so anything else is dropped first.
    expect(parseHelpContacts({ help_contacts: [
      { name: 'Joe', phone: '671-555-0111?body=hi', email: 'joe@example.com?cc=x@example.com', text_ok: true },
      { name: 'Ana', phone: '12', email: 'ana@example.com', text_ok: true },
      { name: 'Lee', phone: '+1 (671) 555-0112', email: 'lee@@example.com' },
    ] })).toEqual([
      { name: 'Ana', role: null, phone: null, email: 'ana@example.com', textOk: false },
      { name: 'Lee', role: null, phone: '+1 (671) 555-0112', email: null, textOk: false },
    ]);
    const profile = parseProfile({
      email: 'tala@example.com', email_verified: true, phone: '6715550100',
      address: { address_line1: '100 Example Rd', city: 'Tamuning', state: 'GU', zip: '96913' },
      address_request: { id: 8, status: 'pending', requested: { address_line1: '200 Sample Ave', city: 'Hagåtña', state: 'GU', zip: '96910' }, submitted_at: '2026-11-21T10:00:00Z' },
      emergency_contacts: [{ id: 1, name: 'Ana Reyes', relationship: 'Sister', phone: '671-555-0199' }],
    });
    expect(profile.emailVerified).toBe(true);
    expect(profile.phoneConfirmed).toBe(false);
    expect(profile.addressRequest).toMatchObject({ id: '8', status: 'pending', submittedAt: '2026-11-21', requested: { line1: '200 Sample Ave' } });
    expect(profile.emergencyContacts).toHaveLength(1);
  });

  it('keeps an address request the employer replaced', () => {
    const profile = parseProfile({ address_request: { id: 10, status: 'superseded', requested: { address_line1: '2 Example Rd', city: 'Tamuning', state: 'GU', zip: '96913' }, submitted_at: '2026-11-19T22:30:00Z', decided_at: '2026-11-20T02:00:00Z' } });
    expect(profile.addressRequest).toMatchObject({ id: '10', status: 'superseded' });
  });

  it('dates an address request by its Guam day, as staff see it', () => {
    // 8:30 AM ChST on Aug 14 is still Aug 13 in UTC.
    const profile = parseProfile({ address_request: { id: 9, status: 'approved', requested: { address_line1: '1 Example Rd', city: 'Tamuning', state: 'GU', zip: '96913' }, submitted_at: '2026-08-13T22:30:00Z', decided_at: '2026-12-31T23:00:00Z' } });
    expect(profile.addressRequest).toMatchObject({ submittedAt: '2026-08-14', decidedAt: '2027-01-01' });
  });

  it('files a check under its pay period\'s pay date year, as the API lists it, whatever its check date', () => {
    const row = parseStatementSummary({ ...summary, pay_period: { ...summary.pay_period, pay_date: '2026-12-31' }, check_date: '2027-01-02' });
    expect(row).toMatchObject({ payDate: '2027-01-02', taxYear: 2026 });
    expect(parseStatementSummary({ id: 'qb-1', source: 'quickbooks', pay_date: '2026-08-14' })?.taxYear).toBe(2026);
  });

  it('drops SSN fragments from profile data', () => {
    expect(parseProfile({ legal_name: 'Example Worker', ssn_last4: '0001' })).not.toHaveProperty('ssnLast4');
  });

  it('follows only https or same-site sign-up URLs', () => {
    expect(signUpUrlFrom({ sign_up_url: 'https://accounts.example.test/x' }, 'https://app.example.test')).toBe('https://accounts.example.test/x');
    expect(signUpUrlFrom({ sign_up_url: '/sign-up?__clerk_ticket=t' }, 'http://127.0.0.1:4175')).toBe('http://127.0.0.1:4175/sign-up?__clerk_ticket=t');
    expect(signUpUrlFrom({ sign_up_url: 'data:text/html,hi' }, 'https://app.example.test')).toBeNull();
  });
});

// PhoneClock#serialize_exception for the review types (kiosk spec 8.14).
describe('clock review exceptions', () => {
  const reviewRow = (overrides: Record<string, unknown> = {}) => ({
    id: '950',
    shift_id: '101',
    exception_type: 'long_break_review',
    authority_kind: 'worker_report',
    capture_channel: 'kiosk',
    related_shift_id: null,
    recorded_at: '2026-12-08T15:35:00+10:00',
    work_date: '2026-12-08',
    workweek_started_on: '2026-12-06',
    timezone: 'Pacific/Guam',
    worker_consented: false,
    employer_consented: false,
    extraordinary_emergency: false,
    reason: 'The break was longer than its limit, so it stays paid until a manager checks it.',
    evidence_summary: 'Unpaid meal open 4 h 35 min; limit 1 h 30 min.',
    actor_name: 'Kiosk (Counter Tablet)',
    actor_label: 'Kiosk (Counter Tablet)',
    authorization_status: 'not_applicable',
    effective_eligible: false,
    metadata: { break_id: '88' },
    ...overrides,
  });

  it('keeps all three review types instead of dropping them', () => {
    for (const type of ['long_break_review', 'stale_shift_review', 'late_delivery_review']) {
      expect(parseClockException(reviewRow({ exception_type: type }))).toMatchObject({
        exceptionType: type,
        actorName: 'Kiosk (Counter Tablet)',
        actorLabel: 'Kiosk (Counter Tablet)',
        authorizationStatus: 'not_applicable',
        effectiveEligible: false,
        captureChannel: 'kiosk',
      });
    }
  });

  it('reads a kiosk row without actor_name by its label, and a review without a status as not applicable', () => {
    const parsed = parseClockException(reviewRow({ actor_name: null, authorization_status: undefined }));
    expect(parsed?.actorName).toBe('Kiosk (Counter Tablet)');
    expect(parsed?.authorizationStatus).toBe('not_applicable');
  });

  it('still drops an unknown type', () => {
    expect(parseClockException(reviewRow({ exception_type: 'mystery_review' }))).toBeNull();
  });
});

describe('employee formatting', () => {
  it('formats money and hours', () => {
    expect(formatMoney('1234.5')).toBe('$1,234.50');
    expect(formatMoney(null)).toBeNull();
    expect(formatHours('38.50')).toBe('38.5');
  });

  it('shows only payment states that are certain', () => {
    expect(paymentStatus({ method: 'direct_deposit', status: 'pending', issuedOn: null, checkNumberLast4: null })).toBeNull();
    expect(paymentStatus({ method: 'direct_deposit', status: 'prepared', issuedOn: null, checkNumberLast4: null })).toBeNull();
    expect(paymentStatus({ method: 'paper_check', status: 'issued', issuedOn: null, checkNumberLast4: '1234' })?.label).toBe('Check delivered');
    expect(paymentStatus({ method: 'paper_check', status: 'voided', issuedOn: null, checkNumberLast4: '1234' })?.tone).toBe('bad');
  });

  it('compares with the previous regular check, and hides when it can\'t', () => {
    const page = parseStatementPage({ statements: [
      { ...summary, id: 3, check_date: '2026-11-20', net_pay: '534.18', total_hours: '38.50' },
      { ...summary, id: 2, check_date: '2026-11-13', pay_period: { ...summary.pay_period, run_purpose: 'bonus' }, net_pay: '100.00' },
      { ...summary, id: 1, check_date: '2026-11-06', net_pay: '570.63', total_hours: '42.00' },
    ] });
    const [latest, bonus, first] = page.statements;
    expect(comparisonLine(latest, page.statements)).toBe('$36.45 less than Nov 6. You worked 3.5 fewer hours.');
    expect(comparisonLine(bonus, page.statements)).toBeNull();
    expect(comparisonLine(first, page.statements)).toBeNull();
    expect(comparisonLine({ ...latest, totalHours: null }, page.statements)).toBe('$36.45 less than Nov 6.');
  });

  it('uses the API\'s previous check, even from another page, and hides when the API says there is none', () => {
    const page = parseStatementPage({ statements: [
      { ...summary, id: 3, check_date: '2026-11-20', net_pay: '534.18', total_hours: '38.50',
        previous: { id: '1', pay_date: '2026-11-06', check_date: '2026-11-06', net_pay: '570.63', total_hours: '42.00' } },
      { ...summary, id: 1, check_date: '2026-11-06', net_pay: '570.63', total_hours: '42.00', previous: null },
    ] });
    const [latest, first] = page.statements;
    expect(latest.previous).toEqual({ id: '1', payDate: '2026-11-06', netPay: '570.63', totalHours: '42.00' });
    expect(comparisonLine(latest, [latest])).toBe('$36.45 less than Nov 6. You worked 3.5 fewer hours.');
    expect(comparisonLine(first, [first, { ...latest, id: '0' }])).toBeNull();
    expect(parseStatementSummary({ ...summary, previous: { id: 'bad id!', pay_date: '2026-11-06' } })?.previous).toBeNull();
  });

  it('writes an address on as few lines as it needs', () => {
    expect(addressLines({ line1: '100 Example Rd', line2: '', city: 'Tamuning', state: 'GU', zip: '96913' })).toEqual(['100 Example Rd', 'Tamuning, GU 96913']);
  });
});

describe('sign-up helpers', () => {
  it('accepts codes typed with spaces, dashes and any case', () => {
    expect(normalizeCode('abcde-fghjk')).toBe('ABCDEFGHJK');
    expect(normalizeCode(' AbC de FGH jk ')).toBe('ABCDEFGHJK');
  });

  it('accepts only real birth dates', () => {
    const now = new Date(2026, 10, 25);
    expect(birthDate({ month: '4', day: '7', year: '1990' }, now)).toBe('1990-04-07');
    expect(birthDate({ month: '2', day: '30', year: '1990' }, now)).toBeNull();
    expect(birthDate({ month: '', day: '7', year: '1990' }, now)).toBeNull();
    expect(birthDate({ month: '1', day: '1', year: '2025' }, now)).toBeNull();
  });
});

describe('parseContext terms', () => {
  it('reads the terms in effect and whether this employee agreed', () => {
    expect(parseContext({ terms: { version: '2026-12-11.terms-v1.privacy-static', title: 'Employee App Terms',
      terms_url: '/legal/terms/1', privacy_url: '/privacy', accepted: false } }).terms).toEqual({
      version: '2026-12-11.terms-v1.privacy-static', title: 'Employee App Terms', termsUrl: '/legal/terms/1', privacyUrl: '/privacy', accepted: false,
    });
  });

  it('drops terms with an unsafe address, so nothing is asked from a bad payload', () => {
    expect(parseContext({ terms: { version: 'v1', title: 'Terms', terms_url: 'javascript:alert(1)', privacy_url: '/privacy', accepted: false } }).terms)
      .toBeUndefined();
  });
});

describe('break options and lunch reports (W-B2)', () => {
  it('falls back to the built-in Short break and Lunch when no break_options came', () => {
    const options = parseClockBreakOptions(undefined, ['unpaid_meal', 'paid_rest'], { restBreakMinutes: 10 });
    expect(options.map((o) => [o.name, o.kind, o.companyBreakTypeId])).toEqual([['Short break', 'paid_rest', null], ['Lunch', 'unpaid_meal', null]]);
  });

  it('keeps the server order and ids of company break types, dropping unknown kinds', () => {
    const options = parseClockBreakOptions([
      { id: '7', company_break_type_id: '7', built_in_key: null, name: 'Smoke break', kind: 'paid_rest', paid: true, expected_minutes: 10 },
      { id: 'x', company_break_type_id: 'x', name: 'Odd', kind: 'nap' },
      { id: 'built_in:unpaid_meal', company_break_type_id: null, built_in_key: 'unpaid_meal', name: 'Lunch', kind: 'unpaid_meal', paid: false },
    ], ['paid_rest']);
    expect(options.map((o) => [o.id, o.companyBreakTypeId, o.name])).toEqual([['7', '7', 'Smoke break'], ['built_in:unpaid_meal', null, 'Lunch']]);
  });

  it('parses reportable lunches and a saved report', () => {
    expect(parseReportableLunches([
      { break_id: 91, shift_id: 802, label: 'Lunch', started_at: '2026-12-05T12:00:00+10:00', ended_at: '2026-12-05T12:30:00+10:00', duration_seconds: 1800 },
      { break_id: null },
    ])).toHaveLength(1);
    expect(parseLunchReport({ lunch_report: { id: 5, shift_id: 802, break_id: 91, recorded_at: '2026-12-06T10:14:00+10:00', capture_channel: 'phone', status: 'waiting_for_manager' } }))
      .toEqual({ id: '5', shiftId: '802', breakId: '91', recordedAt: '2026-12-06T10:14:00+10:00' });
  });
});
