import type { HoursSources } from '@/services/hours-source-choice';
import type { CatalogEntry, SettingValue, Settings } from '@/services/operating-profile';

/**
 * What a setting on How this client runs does, checked against the code that
 * reads it (Jan 2027):
 * - pay: changes what people are paid or what's taken out, or which hours a
 *   new pay run starts from (PayrollIntake::EffectiveSettings,
 *   SupplementalWithholding, HoursSources::Configuration).
 * - payday: changes the pay date suggested for new pay periods (PaydayRule).
 *   Pay amounts stay the same.
 * - access: changes what people can see or do. No pay amount reads it.
 * - note: saved here and read by nothing else.
 */
export type SettingImpact = 'pay' | 'payday' | 'access' | 'note';

const NOTE_ON_FORMS = 'A note only. W-2GU and W-3SS forms use the one in Edit Client.';

/** What to say about one setting when it differs from the rest of its section, or its help text needs correcting. */
const SETTING_NOTES: Record<string, { impact: SettingImpact; note?: string }> = {
  offering: { impact: 'note', note: 'A label. Choosing one also fills in the client portal setting below; you can change that after.' },
  'client_portal.employee_lifecycle_mode': { impact: 'access', note: 'Decides whether the client’s changes to people and pay wait for your approval.' },
  'year_end.kind_of_employer': { impact: 'note', note: NOTE_ON_FORMS },
  'year_end.contact.name': { impact: 'note', note: NOTE_ON_FORMS },
  'year_end.contact.phone': { impact: 'note', note: NOTE_ON_FORMS },
  'year_end.contact.email': { impact: 'note', note: NOTE_ON_FORMS },
  'year_end.native_box12_proposals': { impact: 'access', note: 'Shows suggested amounts in year-end review. Nothing is filed until someone saves them there.' },
};

export function settingNote(key: string): string | undefined {
  return SETTING_NOTES[key]?.note;
}

/** True when nothing in the app acts on this setting, so its help must not say it fills in a form. */
export function isNoteOnly(key: string): boolean {
  return SETTING_NOTES[key]?.impact === 'note';
}

/** impact is null for a section added on the server that nobody has checked yet: the page says nothing about it. */
export type ProfileSectionCopy = { title: string; about: string; impact: SettingImpact | null };

/** The parts of the page that hold profile settings, in page order. */
const SECTION_COPY: Record<string, ProfileSectionCopy> = {
  intake: {
    title: 'Payroll files you import',
    about: 'How tips and overtime are read when hours come in from a payroll file. Hours typed in or sent from a time clock don’t use these.',
    impact: 'pay',
  },
  payday: {
    title: 'Paydays',
    about: 'Sets the payday suggested for new pay periods. Pay periods you already have keep their dates, and pay amounts don’t change.',
    impact: 'payday',
  },
  payroll: {
    title: 'Tax on bonuses and commissions',
    about: 'Changes how much income tax is taken out of a bonus or commission run.',
    impact: 'pay',
  },
  client_portal: {
    title: 'Client portal',
    about: 'What this client’s managers and viewers can see and do. These don’t change anyone’s pay.',
    impact: 'access',
  },
  employee_portal: {
    title: 'Employee app',
    about: 'What workers can see and how they sign in. These don’t change anyone’s pay.',
    impact: 'access',
  },
  year_end: {
    title: 'Year-end contact',
    about: 'Who to call about this client’s year-end forms. The contact and kind of employer are notes: the forms print the ones in Edit Client.',
    impact: 'access',
  },
};

/** Settings shown with the ones they belong with, whatever section the server lists them under. */
const SHOWN_IN: Record<string, string> = {
  offering: 'client_portal',
  hours_source: 'intake',
  intake_adapter: 'intake',
};
const SECTION_SHOWN_IN: Record<string, string> = { core: 'client_portal', platform: 'employee_portal' };

export function sectionOf(field: Pick<CatalogEntry, 'id' | 'section'>): string {
  return SHOWN_IN[field.id] ?? SECTION_SHOWN_IN[field.section] ?? field.section;
}

/** Known sections in page order, then any the server added since, so a new setting is never left off the page. */
export function orderedSections(fields: Pick<CatalogEntry, 'id' | 'section'>[]): string[] {
  const present = new Set(fields.map(sectionOf));
  const known = Object.keys(SECTION_COPY).filter((id) => present.has(id));
  return [...known, ...[...present].filter((id) => !(id in SECTION_COPY))];
}

export function sectionCopy(id: string): ProfileSectionCopy {
  const words = id.replaceAll('_', ' ');
  return SECTION_COPY[id] ?? { title: words.replace(/^./, (letter) => letter.toUpperCase()), about: 'Other settings for this client.', impact: null };
}

export const profileSectionId = (id: string): string => `profile-section-${id}`;

/** Addresses of sections that have since been folded into another one. */
const MOVED_ANCHORS: Record<string, string> = {
  'profile-section-core': 'profile-section-client_portal',
  'profile-section-platform': 'profile-section-employee_portal',
  'profile-modules': 'company-modules',
};

export function sectionFromHash(hash: string): string {
  let id = hash.slice(1);
  try { id = decodeURIComponent(id); } catch { /* not ours: matches no section */ }
  return MOVED_ANCHORS[id] ?? id;
}

const OVERTIME_WORDS: Record<string, string> = {
  source_reports: 'Overtime comes from the file.',
  weekly_split: 'Overtime is worked out from each week’s hours.',
  total_as_regular_warn_over_80: 'All hours count as regular, with a warning over 80.',
  daily_records: 'Overtime is worked out from each day’s hours.',
};
const PAYDAY_WORDS: Record<string, string> = {
  keep_in_calendar_year: 'A payday on a weekend or bank holiday moves to the business day before, and stays in the same year.',
  previous_business_day: 'A payday on a weekend or bank holiday moves to the business day before.',
  next_business_day: 'A payday on a weekend or bank holiday moves to the business day after.',
  no_shift: 'Paydays stay on the scheduled date, even on a weekend or bank holiday.',
};
const BONUS_TAX_WORDS: Record<string, string> = {
  flat_rate: 'Income tax is taken at the flat bonus rate.',
  aggregate: 'Bonuses and commissions are taxed together with regular pay.',
};

const said = (words: Record<string, string>, value: SettingValue | undefined): string | undefined =>
  typeof value === 'string' ? words[value] : undefined;
const sentence = (parts: (string | false | undefined)[]): string => parts.filter(Boolean).join(' ');

/**
 * What's set now, in a sentence or two, for a section that's closed. Null when there's no plain sentence for it.
 * clientManagesPeople is whether the client's own changes are really on: saving the setting alone doesn't start
 * them, and until they start the firm still approves (CompanyFeatures#employee_lifecycle_mode).
 */
export function sectionSummary(id: string, values: Settings, formatLabel: string | null, clientManagesPeople: boolean): string | null {
  switch (id) {
    case 'intake':
      return sentence([
        formatLabel ? `Set up for ${formatLabel}.` : 'No file format chosen.',
        values['tips.default'] === 'already_paid_out' ? 'Tips are already paid out.' : values['tips.default'] === 'paid_in_check' && 'Tips are paid on the check.',
        said(OVERTIME_WORDS, values['overtime.mode']),
      ]);
    case 'payday':
      return said(PAYDAY_WORDS, values['payday.non_business_day_rule']) ?? null;
    case 'payroll':
      return said(BONUS_TAX_WORDS, values['withholding.supplemental_method']) ?? null;
    case 'client_portal': {
      if (typeof values.client_portal_enabled !== 'boolean') return null;
      if (!values.client_portal_enabled) return 'Off. Nobody at this client can sign in.';
      const mode = values['client_portal.employee_lifecycle_mode'];
      return sentence(['On.', mode === 'client_managed' && clientManagesPeople ? 'The client changes people and pay, and you check after.'
        : typeof mode === 'string' && 'Changes to people and pay wait for your approval.']);
    }
    case 'employee_portal': {
      if (typeof values.employee_portal_enabled !== 'boolean') return null;
      if (!values.employee_portal_enabled) return 'Off. Workers can’t sign in.';
      return sentence(['On.', values['employee_portal.phone_sign_in'] === true ? 'Workers can sign in with an email or a phone number.'
        : values['employee_portal.phone_sign_in'] === false && 'Workers sign in with an email.']);
    }
    case 'year_end':
      return values['year_end.contact.name'] ? `Contact: ${String(values['year_end.contact.name'])}.` : 'No contact noted.';
    default:
      return null;
  }
}

export function hoursSourceSummary(sources: HoursSources): string {
  return `New pay runs start from ${sources.primary.label}.`;
}
