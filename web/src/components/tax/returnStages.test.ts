// @vitest-environment jsdom

import { describe, expect, it } from 'vitest';
import type { TaxReturnDetail, TaxWorkflowStage } from '@/services/tax-practice';
import { canClose, stagesAhead } from './returnStages';

const stage = (id: number, name: string, overrides: Partial<TaxWorkflowStage> = {}): TaxWorkflowStage => ({
  id, name, slug: name, description: null, color: null, position: id * 10, notify_client: false, is_active: true, requires_signature_before_entry: false,
  requests_signature_on_entry: false, is_terminal: false, portal_action_kind: 'none', platform_default_key: null, ...overrides,
});
const taxReturn = (overrides: Partial<TaxReturnDetail>) => ({
  id: 71, return_type: 'individual', stage: { id: 1, name: 'Ready to Sign', color: null, is_terminal: false }, signature_status: 'signed', filing_status: 'not_filed', filed_at: null, ...overrides,
}) as TaxReturnDetail;

describe('Where a return goes next', () => {
  const sign = stage(1, 'Ready to Sign', { platform_default_key: 'ready_to_sign' });
  const scan = stage(2, 'Final scan');
  const own = stage(3, 'We file it', { requires_signature_before_entry: true });
  const pickup = stage(5, 'Ready for Pickup', { platform_default_key: 'ready_for_pickup', portal_action_kind: 'ready_for_pickup' });
  const filing = stage(4, 'Filing', { platform_default_key: 'filing', requires_signature_before_entry: true });
  // Every firm has it, and it asks for the signature like a filing stage does.
  const done = stage(9, 'Complete', { platform_default_key: 'complete', is_terminal: true, requires_signature_before_entry: true });
  const names = (active: TaxWorkflowStage[], from: TaxWorkflowStage = sign) => {
    const stages = [...active, done];
    const { toFile, toPickup } = stagesAhead(taxReturn({ stage: { id: from.id, name: from.name, color: null, is_terminal: false } }), stages);
    return [toFile?.name, toPickup?.name];
  };

  it('is never a stage before the one it’s filed in, the firm’s own one too', () => {
    expect(names([sign, scan, filing, pickup])).toEqual(['Filing', 'Ready for Pickup']);
    expect(names([sign, scan, own, { ...filing, is_active: false }, pickup])).toEqual(['We file it', 'Ready for Pickup']);
  });

  it('is only the pickup, when the firm has no stage to file in and the return isn’t in one', () => {
    const prepare = stage(-2, 'In Preparation', { platform_default_key: 'in_preparation' });
    const review = stage(-1, 'In Review', { platform_default_key: 'in_review' });
    const desk = stage(4, 'At the desk');
    const off = { ...filing, is_active: false };
    for (const from of [prepare, review, sign]) expect(names([prepare, review, sign, scan, off, pickup], from)).toEqual([undefined, 'Ready for Pickup']);
    expect(names([prepare, review, sign, scan, off], sign)).toEqual([undefined, undefined]);
    // From the firm's own stage it's filed in, the next one is the next one.
    expect(names([sign, scan, own, desk, pickup], own)).toEqual([undefined, 'At the desk']);
    // Also once it has left that one.
    const counter = stage(6, 'At the counter', { position: 45 });
    expect(names([sign, scan, own, desk, counter, pickup], desk)).toEqual([undefined, 'At the counter']);
    expect(names([sign, scan, { ...off, id: 3, position: 30 }, desk, pickup], { ...off, id: 3, position: 30 })).toEqual([undefined, 'At the desk']);
  });
});

describe('Whether a payment can close the return', () => {
  const done = stage(9, 'Complete', { is_terminal: true, platform_default_key: 'complete' });
  it.each([
    ['filed with an agency', { filing_status: 'filed_drt', filed_at: '2026-12-02T00:00:00Z' }, true],
    ['only the day it was filed', { filing_status: 'not_filed', filed_at: '2026-12-02T00:00:00Z' }, true],
    ['not filed', {}, false],
    ['the filing was rejected', { filing_status: 'rejected', filed_at: '2026-12-02T00:00:00Z' }, false],
    ['filed and not signed', { filing_status: 'filed_drt', filed_at: '2026-12-02T00:00:00Z', signature_status: 'requested' }, false],
    ['a letter', { return_type: 'notice' }, true],
  ] as [string, Partial<TaxReturnDetail>, boolean][])('%s', (_, facts, can) => {
    expect(canClose(taxReturn(facts), done)).toBe(can);
  });
});
