import { expect, it } from 'vitest';
import { paidLeaveStates } from './paidLeavePreview';
import type { ClientChangePrefillRow } from '@/services/api';

const cook = { id: 7, label: 'Cook', rate: '10.0' };
const cashier = { id: 8, label: 'Cashier', rate: '12.5' };
const row = (overrides: Partial<ClientChangePrefillRow>): ClientChangePrefillRow => ({
  change_index: 0, kind: 'paid_leave', employee_id: 1, hours: '16', wage_rate_options: [cook], selected_wage_rate_id: 7, wage_rate_chosen: true, ...overrides,
});
const none = { hours: {}, jobs: {} };
const all = () => true;

it('pays the hours at the regular job’s rate', () => {
  expect(paidLeaveStates([row({})], none, all).get(0)).toMatchObject({ job: cook, pay: 160, valid: true, adjusted: false, needsJob: false, combined: null });
});

it('takes someone with no saved job at their one rate', () => {
  const state = paidLeaveStates([row({ wage_rate_options: [{ label: 'Regular pay rate', rate: '11.0' }], selected_wage_rate_id: undefined })], none, all).get(0)!;
  expect(state).toMatchObject({ pay: 176, valid: true });
});

it('asks for the job when their jobs pay different rates, and never picks one', () => {
  const mixed = row({ wage_rate_options: [cook, cashier], selected_wage_rate_id: undefined, wage_rate_chosen: false });
  expect(paidLeaveStates([mixed], none, all).get(0)).toMatchObject({ job: undefined, needsJob: true, valid: false, pay: null });
  expect(paidLeaveStates([mixed], { hours: {}, jobs: { 0: 8 } }, all).get(0)).toMatchObject({ job: cashier, valid: true, pay: 200 });
});

it('adds several rows for one person up to what the check shows', () => {
  const odd = { id: 7, label: 'Cook', rate: '10.33' };
  const rows = [row({ hours: '0.25', wage_rate_options: [odd] }), row({ change_index: 1, hours: '0.25', wage_rate_options: [odd] })];
  const states = paidLeaveStates(rows, none, all);
  // 0.5 hours at $10.33 is $5.17 on the check, not $2.58 twice.
  expect([states.get(0)!.pay, states.get(1)!.pay]).toEqual([5.17, 5.17]);
  expect(states.get(1)!.combined).toEqual({ hours: '0.5', pay: 5.17 });
  expect(paidLeaveStates(rows, none, change => change.change_index === 0).get(0)!.combined).toBeNull();
});

it('keeps all of one person’s time off on one job', () => {
  const rows = [row({ wage_rate_options: [cook, cashier] }), row({ change_index: 1, wage_rate_options: [cook, cashier] })];
  const states = paidLeaveStates(rows, { hours: {}, jobs: { 1: 8 } }, all);
  [0, 1].forEach(index => expect(states.get(index)).toMatchObject({ valid: false, pay: null, combined: null, error: expect.stringMatching(/^Choose the same job for all of/) }));
  // Turning one down leaves one job.
  expect(paidLeaveStates(rows, { hours: {}, jobs: { 1: 8 } }, change => change.change_index === 0).get(0)).toMatchObject({ valid: true, pay: 160 });
});

it.each(['0', '', '-4', '1001', '8.125'])('refuses %s hours', hours => {
  expect(paidLeaveStates([row({})], { hours: { 0: hours }, jobs: {} }, all).get(0)).toMatchObject({ valid: false, adjusted: true, pay: null });
});
