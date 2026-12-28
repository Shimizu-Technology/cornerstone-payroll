import { describe, expect, it } from 'vitest';
import { addRates, constrainWorkerId, dollars, fileSize, modificationLabel, wh347Filename } from './labels';

describe('certified payroll labels', () => {
  it('adds a basic and a fringe rate to at least cents without floating-point drift', () => {
    expect(addRates('17.48', '1.25')).toBe('18.73');
    expect(addRates('11.45', '0.00')).toBe('11.45');
    expect(addRates('11.1', '0.2')).toBe('11.30');
    expect(addRates('17.4825', '1.25')).toBe('18.7325');
    expect(addRates('17.485', '1.25')).toBe('18.735');
    expect(addRates('16', '1')).toBe('17.00');
    expect(addRates('0.07', '0.01')).toBe('0.08');
  });

  it('shows dollars and file sizes plainly', () => {
    expect(dollars('11.45')).toBe('$11.45');
    expect(dollars(null)).toBe('—');
    expect(fileSize(512)).toBe('512 B');
    expect(fileSize(20480)).toBe('20 KB');
    expect(fileSize(3 * 1024 * 1024)).toBe('3.0 MB');
  });

  it('names a WH-347 download the way the server does, with the revision and SUPERSEDED marks', () => {
    const base = { project_code: 'PROJ-A', payroll_sequence_number: 4, revision_number: 0, week_ending_on: '2026-06-13', status: 'draft' as const };
    expect(wh347Filename(base)).toBe('WH-347_PROJ-A_Payroll_4_week_ending_2026-06-13_DRAFT.pdf');
    expect(wh347Filename({ ...base, revision_number: 2 })).toBe('WH-347_PROJ-A_Payroll_4_Rev2_week_ending_2026-06-13_DRAFT.pdf');
    expect(wh347Filename({ ...base, revision_number: 1, status: 'superseded' as const }))
      .toBe('WH-347_PROJ-A_Payroll_4_Rev1_week_ending_2026-06-13_SUPERSEDED.pdf');
    expect(wh347Filename({ ...base, project_code: ' Hagåtña Rd / Phase 2 ' })).toBe('WH-347_Hagatna_Rd_Phase_2_Payroll_4_week_ending_2026-06-13_DRAFT.pdf');
  });

  it('lets Backspace clear a W- worker ID, and still adds the dash once a character follows the W', () => {
    expect(constrainWorkerId('W')).toBe('W');
    expect(constrainWorkerId('w')).toBe('W');
    expect(constrainWorkerId('W-')).toBe('W-');
    expect(constrainWorkerId('W1')).toBe('W-1');
    expect(constrainWorkerId('')).toBe('');
  });

  it('reads a bare modification number as "Mod N" and shows one that names itself as it is', () => {
    expect(modificationLabel('3')).toBe('Mod 3');
    expect(modificationLabel('Rev 27')).toBe('Rev 27');
  });
});
