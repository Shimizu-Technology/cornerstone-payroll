import { STRINGS, type StringKey } from './strings.en';
import { workDurationParts } from '@/lib/work-duration';

export type StringParams = Record<string, string | number>;

// Accented look-alikes for the pseudo-locale, so an unexternalized string
// stands out and layouts get tested with 40% longer text (spec 9, P13).
const ACCENTS: Record<string, string> = {
  a: 'ä', c: 'ç', e: 'é', g: 'ĝ', h: 'ĥ', i: 'ï', k: 'ķ', l: 'ŀ', n: 'ñ', o: 'ö', r: 'ř', s: 'š', t: 'ť', u: 'ü', w: 'ŵ', y: 'ý', z: 'ž',
  A: 'Ä', C: 'Ç', E: 'É', G: 'Ĝ', H: 'Ĥ', I: 'Ï', K: 'Ķ', L: 'Ŀ', N: 'Ñ', O: 'Ö', R: 'Ř', S: 'Š', T: 'Ť', U: 'Ü', W: 'Ŵ', Y: 'Ý', Z: 'Ž',
};
const PSEUDO_FILLER = 'ŀöñĝéř ťéxť ƒöř ťřäñšľäťïöñ çĥéçķ ŵïťĥ šöɱé éxťřä ŵöřðš äðððéð ĥéřé ťö ťéšť ŵřäþþïñĝ';

/** Accents every letter outside {tokens} and pads the string by 40%. */
export function pseudoize(template: string): string {
  const accented = template.replace(/(\{\w+\})|([A-Za-z])/g, (match, token: string | undefined) => (
    token ? token : ACCENTS[match] ?? match
  ));
  const visible = template.replace(/\{\w+\}/g, '').length;
  const extra = Math.ceil(visible * 0.4);
  if (extra <= 2) return accented;
  let pad = '';
  while (pad.length < extra) pad += PSEUDO_FILLER;
  return `${accented} ${pad.slice(0, extra).trim()}`;
}

let pseudoOverride: boolean | null = null;

/** Dev-only: `?kioskPseudo=1` turns the pseudo-locale on. Never in a production build. */
export function isPseudoLocale(): boolean {
  if (pseudoOverride !== null) return pseudoOverride;
  if (!import.meta.env.DEV || typeof window === 'undefined') return false;
  try {
    return new URLSearchParams(window.location.search).get('kioskPseudo') === '1';
  } catch {
    return false;
  }
}

/** Test seam for the pseudo-locale. Pass null to go back to the URL check. */
export function setPseudoLocaleForTest(value: boolean | null): void {
  pseudoOverride = value;
}

export function interpolate(template: string, params?: StringParams): string {
  if (!params) return template;
  return template.replace(/\{(\w+)\}/g, (_, name: string) => {
    const value = params[name];
    return value === undefined || value === null ? '' : String(value);
  });
}

export function t(key: StringKey, params?: StringParams): string {
  const template: string = STRINGS[key];
  return interpolate(isPseudoLocale() ? pseudoize(template) : template, params);
}

/** "1 second", "10 seconds": waits are always written in words (4.4; revision 5, "1 second"). */
export function secondsWords(seconds: number): string {
  const whole = Math.max(0, Math.ceil(seconds));
  return whole === 1 ? t('time.second') : t('time.seconds', { n: whole });
}

/** "3 h 12 min" or "34 min". Durations past an hour are never written in minutes alone. */
export function durationShort(totalSeconds: number, roundDown = false): string {
  const { hours: h, minutes: m } = workDurationParts(Math.max(0, totalSeconds), roundDown);
  return h ? t('dur.hm', { h, m }) : t('dur.m', { m });
}

/** Live ticking elapsed time: "0:01:24" or "11:00:00", updated every second while open. */
export function durationLive(totalSeconds: number): string {
  const sec = Math.max(0, Math.floor(totalSeconds));
  const h = Math.floor(sec / 3600);
  const m = Math.floor((sec % 3600) / 60);
  const s = sec % 60;
  return `${h}:${String(m).padStart(2, '0')}:${String(s).padStart(2, '0')}`;
}

/** "26 hours 3 minutes", "1 hour 1 minute": the check's fact is written in words (4.19, 4.20; CU2-B2). */
export function durationWords(totalSeconds: number): string {
  const sec = Math.max(0, Math.floor(totalSeconds));
  const h = Math.floor(sec / 3600);
  const m = Math.floor((sec % 3600) / 60);
  const hours = h === 1 ? t('dur.word.hour') : t('dur.word.hours', { n: h });
  const minutes = m === 1 ? t('dur.word.minute') : t('dur.word.minutes', { n: m });
  if (h === 0) return minutes;
  return m === 0 ? hours : `${hours} ${minutes}`;
}

function formatIn(ms: number, timeZone: string, options: Intl.DateTimeFormatOptions): string {
  try {
    return new Intl.DateTimeFormat('en-US', { timeZone, ...options }).format(new Date(ms));
  } catch {
    return new Intl.DateTimeFormat('en-US', options).format(new Date(ms));
  }
}

/** Site time, "7:04 AM". */
export function formatClock(ms: number, timeZone: string): string {
  return formatIn(ms, timeZone, { hour: 'numeric', minute: '2-digit', hour12: true });
}

/** "Sunday, December 6": the month is always spelled out (4.2). */
export function formatLongDate(ms: number, timeZone: string): string {
  return formatIn(ms, timeZone, { weekday: 'long', month: 'long', day: 'numeric' });
}

/** "Monday", for an earlier day's start (4.5, 4.20). */
export function formatWeekday(ms: number, timeZone: string): string {
  return formatIn(ms, timeZone, { weekday: 'long' });
}

/** The site's calendar date, "2026-12-07", to tell whether a start was on an earlier day. */
export function siteDateKey(ms: number, timeZone: string): string {
  return formatIn(ms, timeZone, { year: 'numeric', month: '2-digit', day: '2-digit' });
}

/** "January 5", for the renewal notices. */
export function formatMonthDay(ms: number, timeZone: string): string {
  return formatIn(ms, timeZone, { month: 'long', day: 'numeric' });
}

/** "January 6, 2027", for the setup expiry line (4.18). */
export function formatFullDate(ms: number, timeZone: string): string {
  return formatIn(ms, timeZone, { month: 'long', day: 'numeric', year: 'numeric' });
}
