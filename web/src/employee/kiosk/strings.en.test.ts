/** @vitest-environment node */
import { readdirSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { KNOWN_ERROR_CODES } from './errors';
import { pseudoize, secondsWords, setPseudoLocaleForTest, t } from './i18n';
import { isManagerKey, STRINGS, type StringKey } from './strings.en';

const entries = Object.entries(STRINGS) as [StringKey, string][];
const workerEntries = entries.filter(([key]) => !isManagerKey(key));

// Flesch-Kincaid grade (U §5.1): 0.39 × words/sentence + 11.8 × syllables/word − 15.59.
function syllables(word: string): number {
  const w = word.toLowerCase().replace(/[^a-z]/g, '');
  if (!w) return 0;
  if (w.length <= 3) return 1;
  const trimmed = w.replace(/(?:[^laeiouy]es|ed|[^laeiouy]e)$/, '').replace(/^y/, '');
  const groups = trimmed.match(/[aeiouy]{1,2}/g);
  return Math.max(1, groups ? groups.length : 1);
}

function prose(text: string): string {
  // Tokens become a short word; times and numbers read as one word.
  return text.replace(/\{\w+\}/g, 'it').replace(/›/g, ',');
}

function fleschKincaid(text: string): number {
  const clean = prose(text);
  const sentences = Math.max(1, (clean.match(/[.!?…]+(\s|$)/g) ?? []).length);
  const words = clean.split(/\s+/).map((w) => w.replace(/[^A-Za-z0-9'’-]/g, '')).filter(Boolean);
  const syll = words.reduce((sum, w) => sum + syllables(w), 0);
  return 0.39 * (words.length / sentences) + 11.8 * (syll / words.length) - 15.59;
}

function sourceFiles(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) return sourceFiles(full);
    return /\.tsx?$/.test(entry.name) && !/\.test\.tsx?$/.test(entry.name) ? [full] : [];
  });
}

afterEach(() => setPseudoLocaleForTest(null));

describe('strings.en.ts', () => {
  it('has every key the time clock components use', () => {
    const files = [...sourceFiles(__dirname), path.resolve(__dirname, '../kiosk.tsx')].filter((file) => !file.endsWith('strings.en.ts'));
    const used = new Set<string>();
    for (const file of files) {
      const source = readFileSync(file, 'utf8');
      for (const match of source.matchAll(/\bt\(\s*'([^']+)'/g)) used.add(match[1]);
      for (const match of source.matchAll(/'([a-zA-Z]+(?:\.[A-Za-z0-9_]+)+)'/g)) {
        if (/^(idle|error|lock|exit|still|stop|keypad|live|hdr|boot|notice|notSaved|unconf|offline|setup|status|actions|common|time|dur)\./.test(match[1])) {
          used.add(match[1]);
        }
      }
    }
    const missing = [...used].filter((key) => !(key in STRINGS));
    expect(missing).toEqual([]);
    expect(used.size).toBeGreaterThan(40);
  });

  it('never contains an API code, a status number or an underscore', () => {
    for (const [key, value] of entries) {
      expect(value, key).not.toMatch(/_/);
      expect(value, key).not.toMatch(/\b[45]\d\d\b/);
      for (const code of KNOWN_ERROR_CODES) expect(value, key).not.toContain(code);
    }
  });

  it('keeps worker-facing strings free of the banned phrases', () => {
    const banned = [
      /may not have saved/i, /not saved yet/i, /I'm done/i, /signed out/i, /couldn't confirm/i, /write down/i,
      /yesterday/i, /is that right\?/i, /if your company allows it/i,
      /\bPayroll (?:can't|couldn't|didn't|is down|isn't|failed|could not)/i,
      // A duration over 59 written only in minutes (CU2-B2).
      /\b(?:[6-9]\d|\d{3,}) minutes?\b/i,
    ];
    for (const [key, value] of workerEntries) {
      for (const pattern of banned) expect(value, `${key}: ${pattern}`).not.toMatch(pattern);
    }
  });

  it('starts every check answer with "Yes," or "No,"', () => {
    const answers: StringKey[] = ['check.stillBreak', 'check.forgotBreak', 'check.stillWorking', 'check.forgotOut', 'meal.offDuty', 'meal.notOffDuty'];
    for (const key of answers) expect(STRINGS[key], key).toMatch(/^(Yes|No), /);
  });

  it('keeps the revision 5 stop-screen copy', () => {
    expect(t('stop.workerDo', { time: '5:46 AM' })).toBe("Remember this time: 5:46 AM. Tell your manager. They'll add it for you.");
    expect(STRINGS['stop.pausedLine']).toBe("You can't clock in or out here right now.");
    expect(STRINGS['stop.phoneOk']).toBe('You can use your phone instead. Sign in on your phone to clock in, clock out or end a break.');
  });

  // Dafne signs off on this exact English (spec 15, handoff "Dafne's open sign-offs" 1). A change here
  // is a wording change for her, not a refactor.
  // W-B2 (revision-7): the break buttons say Lunch and Short break; the after-lunch question itself is unchanged.
  it('keeps the revision 6 break, meal question and check wording verbatim (4.8, 4.9, 4.19, 4.20, 12 #7, #20)', () => {
    expect(STRINGS['break.whichTitle']).toBe('Which break are you taking?');
    expect(STRINGS['break.rest']).toBe('Short break');
    expect(t('actions.restBreakSub', { minutes: 15 })).toBe('15 min · Paid');
    expect(STRINGS['break.meal']).toBe('Lunch');
    // Revision 8 (Dec 26, 2026): a lunch is unpaid whatever its length.
    expect(t('actions.mealBreakSub')).toBe('Unpaid if off duty the whole time');
    expect(t('actions.lunchSub')).toBe('Unpaid');
    expect(STRINGS['meal.notEnded']).toBe('Your lunch has NOT ended yet. Answer to end it.');
    expect(t('meal.eyebrow', { name: 'Lunch', dur: '34 min' })).toBe('Lunch · 34 min');
    expect(STRINGS['meal.question']).toBe('Were you fully off duty for your whole lunch?');
    expect(STRINGS['meal.payLine']).toBe('If you worked or had to stay responsible for any duties, your lunch is paid.');
    expect(STRINGS['meal.help']).toBe('Work means any task, even a short one.');
    expect(STRINGS['meal.offDuty']).toBe('Yes, completely off duty');
    expect(STRINGS['meal.notOffDuty']).toBe('No, or I’m unsure');
    expect(STRINGS['meal.over30']).toBe('We need to ask about your lunch before saving.');
    expect(t('check.breakFact', { type: 'lunch', time: '11:00 AM', ago: '4 hours 35 minutes' }))
      .toBe('Your lunch started at 11:00 AM. That was 4 hours 35 minutes ago.');
    expect(STRINGS['check.breakQ']).toBe('Are you still on your break?');
    expect(STRINGS['check.breakHelp']).toBe('Tap No if you came back earlier and forgot to end your break. Your manager will fix the time.');
    expect(STRINGS['check.stillBreak']).toBe('Yes, still on break');
    expect(STRINGS['check.forgotBreak']).toBe('No, I forgot to end it');
    expect(t('check.shiftFactDay', { day: 'Sunday', time: '7:02 AM', ago: '26 hours 3 minutes' }))
      .toBe('You clocked in on Sunday at 7:02 AM. That was 26 hours 3 minutes ago.');
    expect(STRINGS['check.shiftQ']).toBe('Are you still working?');
    expect(STRINGS['check.stillWorking']).toBe('Yes, still working');
    expect(STRINGS['check.forgotOut']).toBe('No, I forgot to clock out');
    // The long-break pay rule: paid for now, and the manager fixes it (4.19, 8.11).
    expect(`${STRINGS['notice.longBreak.t']} ${STRINGS['notice.longBreak.b']}`)
      .toBe('Your manager will check this break. It is longer than usual, so it stays paid for now. Now choose: back to work, or go home.');
    expect(`${STRINGS['notice.forgotBreak.t']} ${STRINGS['notice.forgotBreak.b']}`)
      .toBe('Your manager will fix your break time. Now choose: back to work, or go home.');
    expect(STRINGS['cd.longBreak']).toBe('This break is longer than usual, so your manager will check it. It stays paid for now.');
    expect(t('cd.forgotBreak', { type: 'Lunch' })).toBe('Lunch ends now. Your manager will fix the time.');
    expect(t('success.longBreak', { type: 'Lunch', dur: '4 h 35 min' })).toBe('Lunch: 4 h 35 min · paid for now. Your manager will check it.');
    expect(t('success.forgotBreak', { type: 'Lunch' })).toBe('Lunch: paid for now. Your manager will check the time.');
    expect(STRINGS['cd.cancelSub.break_end_clock_out']).toBe("Don't end my break or clock out");
    expect(STRINGS['success.leaving']).toBe('Your manager will fix your time');
    expect(STRINGS['actions.leaving']).toBe("I'm going home now");
  });

  it('reads at a 6th-grade level or lower on worker-facing strings', () => {
    // Short labels ("Continue") give meaningless per-string scores, so every
    // worker string of 8 words or more is scored alone, and the whole worker
    // corpus is scored together.
    const scored = workerEntries
      .filter(([, value]) => prose(value).split(/\s+/).filter(Boolean).length >= 8)
      .map(([key, value]) => [key, Math.round(fleschKincaid(value) * 10) / 10] as const);
    expect(scored.length).toBeGreaterThan(40);
    const over = scored.filter(([, grade]) => grade > 6);
    expect(over).toEqual([]);
    const corpus = workerEntries.map(([, value]) => (/[.!?…]$/.test(value) ? value : `${value}.`)).join(' ');
    expect(fleschKincaid(corpus)).toBeLessThanOrEqual(6);
  });

  it('writes waits in words, with "1 second" singular', () => {
    expect(secondsWords(1)).toBe('1 second');
    expect(secondsWords(0.2)).toBe('1 second');
    expect(secondsWords(10)).toBe('10 seconds');
  });
});

describe('pseudo-locale', () => {
  it('accents letters, keeps tokens and pads by about 40%', () => {
    const out = pseudoize('Worker number {code}');
    expect(out).toContain('{code}');
    expect(out.startsWith('Ŵöřķéř ñümbéř')).toBe(true);
    expect(out.length).toBeGreaterThanOrEqual(Math.floor('Worker number '.length * 1.4));
  });

  it('matches its snapshot for the idle screen strings', () => {
    setPseudoLocaleForTest(true);
    expect({
      prompt: t('idle.promptPin'),
      chip: t('idle.codeChip', { code: '1042' }),
      wait: t('lock.waitBtn', { time: '10 seconds' }),
      wrong: t('error.wrongPin.t'),
    }).toMatchInlineSnapshot(`
      {
        "chip": "Ŵöřķéř ñümbéř 1042 ŀöñĝéř",
        "prompt": "Éñťéř ýöüř PÏÑ ŀöñĝéř",
        "wait": "Ŵäïť 10 seconds",
        "wrong": "Ťĥäť PÏÑ dïdñ'ť ŵöřķ. ŀöñĝéř ťé",
      }
    `);
  });

  it('is off unless the dev-only URL flag turns it on', () => {
    expect(t('idle.continue')).toBe('Continue');
  });
});
