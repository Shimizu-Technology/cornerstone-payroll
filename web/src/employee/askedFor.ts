// "What you asked for": the worker's own requests and the answers, in one list
// (time changes, a new home address, a W-4), so nobody has to remember which
// screen each answer shows on. Built only from what the app already reads for
// this worker; each screen a request came from keeps its own details.
import { sentenceStart } from '@/lib/firmName';
import { askManager, companyFor, type EmployeeBrand } from './brand';
import type { EmployeeProfile } from './contracts';
import { guamParts, unpaidBreakWholeMinutes, type EntryChangesState } from './entry-changes-contracts';
import { addressLines, daysBetween, longDate, shortDate } from './format';
import type { W4SignatureHistory } from './w4-contracts';
import { WITHHOLDING_PATH } from './withholding';

export type AskedStatus = 'waiting' | 'approved' | 'refused' | 'replaced';

export interface AskedItem {
  key: string;
  /** "Time change for Dec 26" */
  title: string;
  status: AskedStatus;
  /** The Guam day of the answer; null while waiting, or when only the answer is known (a W-4). */
  answeredOn: string | null;
  /** What was asked for, in the worker's own terms. */
  detail: string | null;
  /** When it was asked or answered, and by whom while waiting. */
  when: string;
  /** What they said: the reviewer's note, or who to ask when there is none. */
  answer: string | null;
  link: { to: string; label: string };
  /** Newest first within waiting and answered. */
  sortAt: string;
}

export interface AskedSources {
  /** Null when this worker doesn't have that part of the app, or it hasn't loaded. */
  entryChanges: EntryChangesState | null;
  profile: EmployeeProfile | null;
  w4Signatures: W4SignatureHistory[] | null;
}

export interface AskedWords {
  brand: EmployeeBrand;
  contractor: boolean;
  firm: string;
  /** Guam's date today (YYYY-MM-DD). */
  today: string;
}

/** My info's list, for the line on Home that opens it. */
export const ASKED_FOR_ANCHOR = 'asked-for';
/** My info's Home address card, where a waiting request is changed or cancelled. */
export const HOME_ADDRESS_ANCHOR = 'home-address';
/** Answers stay on the list this long, about as long as the time clock keeps a shift's request. */
export const ANSWERS_KEPT_DAYS = 60;
/** Home mentions an answer for its first week. */
const JUST_ANSWERED_DAYS = 7;

function within(day: string | null, today: string, days: number): boolean {
  const age = day ? daysBetween(day, today) : null;
  return age !== null && age <= days;
}

function guamClock(iso: string): string {
  return new Date(iso).toLocaleTimeString('en-US', { timeZone: 'Pacific/Guam', hour: 'numeric', minute: '2-digit' });
}

/** "8:30 AM – 12:00 PM", naming a day only when it isn't the shift's own. */
function timeRange(inAt: string, outAt: string, shiftDay: string): string {
  const [inDay, outDay] = [guamParts(inAt).date, guamParts(outAt).date];
  return `${inDay === shiftDay ? '' : `${shortDate(inDay)} `}${guamClock(inAt)} – ${outDay === inDay ? '' : `${shortDate(outDay)} `}${guamClock(outAt)}`;
}

function timeChanges(changes: EntryChangesState, { brand, contractor }: AskedWords): AskedItem[] {
  return Object.values(changes.shifts).flatMap(({ changeRequest: request, effective }): AskedItem[] => {
    // Cancelled means the worker withdrew the entry themselves: there is no answer to show.
    if (request?.kind !== 'change' || !['pending', 'approved', 'rejected'].includes(request.status)) return [];
    const status = request.status === 'pending' ? 'waiting' : request.status === 'approved' ? 'approved' : 'refused';
    const shiftDay = guamParts(effective.clockedInAt).date;
    const asked = guamParts(request.requestedAt);
    // An answer with no time of its own is placed by when it was asked.
    const answered = guamParts(request.decidedAt ?? request.requestedAt);
    const { requestedClockedInAt: inAt, requestedClockedOutAt: outAt, requestedUnpaidBreakSeconds: unpaid } = request;
    return [{
      key: `time-${request.id}`,
      title: `Time change for ${shortDate(shiftDay)}`,
      status,
      answeredOn: status === 'waiting' ? null : answered.date,
      detail: inAt && outAt
        ? `You asked for ${timeRange(inAt, outAt, shiftDay)}${unpaid === null ? '' : `, ${unpaidBreakWholeMinutes(unpaid)} min unpaid break`}.`
        : null,
      when: status === 'waiting' ? waitingLine(asked.date, brand, contractor) : `Answered ${longDate(answered.date)}.`,
      answer: status === 'waiting' ? null : reply(request.decisionReason, status, brand, contractor),
      link: { to: '/clock#recent-shifts', label: 'See your shifts' },
      sortAt: status === 'waiting' ? `${asked.date}T${asked.time}` : `${answered.date}T${answered.time}`,
    }];
  });
}

function waitingLine(askedOn: string | null, brand: EmployeeBrand, contractor: boolean): string {
  return `${askedOn ? `Asked ${longDate(askedOn)}. ` : ''}${companyFor(brand, contractor, true)} hasn't answered yet.`;
}

function reply(note: string | null, status: AskedStatus, brand: EmployeeBrand, contractor: boolean): string | null {
  if (note) return `They said: ${note}`;
  return status === 'refused' ? `They didn't give a reason. ${askManager(brand, 'Ask your manager', contractor)}` : null;
}

function profileChanges(profile: EmployeeProfile, { brand, contractor }: AskedWords): AskedItem[] {
  const items: AskedItem[] = [];
  const request = profile.addressRequest;
  if (request) {
    const status = ({ pending: 'waiting', approved: 'approved', rejected: 'refused', superseded: 'replaced' } as const)[request.status];
    const answeredOn = status === 'waiting' ? null : request.decidedAt ?? request.submittedAt;
    items.push({
      key: `address-${request.id}`,
      title: 'New home address',
      status,
      answeredOn,
      detail: `You asked for ${addressLines(request.requested).join(', ')}.`,
      when: status === 'waiting' ? waitingLine(request.submittedAt, brand, contractor) : answeredOn ? `Answered ${longDate(answeredOn)}.` : '',
      answer: status === 'replaced'
        ? `Replaced by a change from ${contractor ? 'the company' : 'your employer'}.`
        : status === 'waiting' ? null : reply(request.decisionNote, status, brand, contractor),
      link: { to: `/my-info#${HOME_ADDRESS_ANCHOR}`, label: 'Go to Home address' },
      sortAt: (status === 'waiting' ? request.submittedAt : answeredOn) ?? '',
    });
  }
  // The worker's own request from an earlier sign-in. One a manager or the payroll office sent isn't theirs to list.
  const other = profile.otherRequest;
  if (other?.from === 'you') {
    items.push({
      key: 'other-request',
      title: other.address ? 'Change to your address' : 'Change to your details',
      status: 'waiting',
      answeredOn: null,
      detail: null,
      when: waitingLine(other.sentOn, brand, contractor),
      answer: null,
      link: { to: `/my-info#${HOME_ADDRESS_ANCHOR}`, label: 'Go to Home address' },
      sortAt: other.sentOn ?? '',
    });
  }
  return items;
}

/** Only the newest W-4 they signed: an earlier one no longer decides anything. The app isn't told the day it was decided. */
function newestW4(signatures: W4SignatureHistory[], { firm, today }: AskedWords): AskedItem[] {
  const newest = [...signatures].sort((a, b) => b.received_on.localeCompare(a.received_on))[0];
  if (!newest || newest.status === 'superseded') return [];
  const status = newest.status === 'pending' ? 'waiting' : newest.status === 'applied' ? 'approved' : 'refused';
  if (status !== 'waiting' && !within(newest.received_on, today, ANSWERS_KEPT_DAYS)) return [];
  return [{
    key: `w4-${newest.id}`,
    title: 'New W-4',
    status,
    answeredOn: null,
    detail: null,
    when: `Signed ${longDate(newest.received_on)}.${status === 'waiting' ? ` ${sentenceStart(firm)} is still checking it.` : ''}`,
    answer: status === 'refused' ? `They couldn't use it: ${newest.rejection_reason ?? 'the form could not be used'}. Your withholding hasn't changed.` : null,
    link: { to: WITHHOLDING_PATH, label: 'Go to your W-4' },
    sortAt: newest.received_on,
  }];
}

/** Everything waiting, newest first, then the answers from the last 60 days, newest first. */
export function askedItems({ entryChanges, profile, w4Signatures }: AskedSources, words: AskedWords): AskedItem[] {
  const all = [
    ...(entryChanges ? timeChanges(entryChanges, words) : []),
    ...(profile ? profileChanges(profile, words) : []),
    ...(w4Signatures ? newestW4(w4Signatures, words) : []),
  ];
  const newestFirst = (a: AskedItem, b: AskedItem): number => b.sortAt.localeCompare(a.sortAt);
  return [
    ...all.filter((item) => item.status === 'waiting').sort(newestFirst),
    ...all.filter((item) => item.status !== 'waiting' && (item.answeredOn === null || within(item.answeredOn, words.today, ANSWERS_KEPT_DAYS))).sort(newestFirst),
  ];
}

const HOME_VERBS: Record<AskedStatus, string> = {
  waiting: 'is waiting for an answer', approved: 'was approved', refused: "wasn't approved", replaced: 'was replaced',
};

/** Home's one line: what is waiting and what was answered this past week. Null when there is neither. */
export function homeAskedLine(items: AskedItem[], today: string): string | null {
  const waiting = items.filter((item) => item.status === 'waiting');
  const answered = items.filter((item) => item.status !== 'waiting' && within(item.answeredOn, today, JUST_ANSWERED_DAYS));
  const shown = [...answered, ...waiting];
  if (shown.length === 0) return null;
  if (shown.length === 1) {
    const [{ title, status }] = shown;
    const subject = title.startsWith('Change to your') ? title : `Your ${title[0].toLowerCase()}${title.slice(1)}`;
    return `${subject} ${HOME_VERBS[status]}.`;
  }
  return `You asked for ${shown.length} changes: ${[
    answered.length > 0 && `${answered.length} answered`, waiting.length > 0 && `${waiting.length} waiting`,
  ].filter(Boolean).join(', ')}.`;
}
