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
    const answers: StringKey[] = ['check.stillBreak', 'check.forgotBreak', 'check.stillWorking', 'check.forgotOut', 'meal.no', 'meal.yes'];
    for (const key of answers) expect(STRINGS[key], key).toMatch(/^(Yes|No), /);
  });

  it('keeps the revision 5 stop-screen copy', () => {
    expect(t('stop.workerDo', { time: '5:46 AM' })).toBe("Remember this time: 5:46 AM. Tell your manager. They'll add it for you.");
    expect(STRINGS['stop.pausedLine']).toBe("You can't clock in or out here right now.");
    expect(STRINGS['stop.phoneOk']).toBe('You can use your phone instead. Sign in on your phone to clock in, clock out or end a break.');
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
