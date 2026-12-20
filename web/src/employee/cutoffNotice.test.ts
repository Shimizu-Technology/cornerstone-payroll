import { describe, expect, it } from 'vitest';
import { parseCutoffNotice, parseWaitingForApproval } from './api';
import { cutoffNoticeTitle } from './cutoffNoticeText';

const RAW = {
  notice_id: '143.0.1797490800', stage: '24h', cutoff_at: '2026-12-17T17:00:00+10:00', time_zone: 'Pacific/Guam',
  period: { start_date: '2026-12-01', end_date: '2026-12-15' }, acknowledged: false,
};

describe('phone cutoff notice (#879)', () => {
  it('parses the server notice and refuses anything malformed', () => {
    expect(parseCutoffNotice(RAW)).toEqual({
      noticeId: '143.0.1797490800', stage: '24h', cutoffAt: '2026-12-17T17:00:00+10:00', timeZone: 'Pacific/Guam',
      period: { startDate: '2026-12-01', endDate: '2026-12-15' }, acknowledged: false,
    });
    expect(parseCutoffNotice({ ...RAW, stage: '48h' })).toMatchObject({ stage: '48h' });
    expect(parseCutoffNotice(null)).toBeNull();
    expect(parseCutoffNotice({ ...RAW, stage: 'none' })).toBeNull();
    expect(parseCutoffNotice({ ...RAW, period: null })).toBeNull();
  });

  it('parses the waiting count and refuses anything malformed', () => {
    const raw = { count: 2, cutoff_at: RAW.cutoff_at, cutoff_passed: false, time_zone: RAW.time_zone, period: RAW.period };
    expect(parseWaitingForApproval(raw)).toEqual({
      count: 2, cutoffAt: RAW.cutoff_at, cutoffPassed: false, timeZone: 'Pacific/Guam', period: { startDate: '2026-12-01', endDate: '2026-12-15' },
    });
    for (const bad of [null, { ...raw, count: '2' }, { ...raw, count: -1 }, { ...raw, period: null }]) expect(parseWaitingForApproval(bad)).toBeNull();
  });

  it('words each stage in the cutoff time zone', () => {
    const notice = parseCutoffNotice(RAW)!;
    expect(cutoffNoticeTitle(notice)).toBe('Time cutoff for Dec 1–15 is Thu, Dec 17, 5:00 PM.');
    expect(cutoffNoticeTitle({ ...notice, stage: '4h' })).toBe('Time cutoff for Dec 1–15 is soon, Thu, Dec 17, 5:00 PM.');
    expect(cutoffNoticeTitle({ ...notice, stage: 'locked', period: { startDate: '2026-12-16', endDate: '2027-01-01' } }))
      .toBe('Time cutoff for Dec 16–Jan 1 has passed.');
  });
});
