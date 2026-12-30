/**
 * What the client portal carries, in router state (never the URL), from
 * saving a new hire to sending their hours on a New hire row: the name, and
 * the pay the manager just saved.
 */
export type NewHireLink = {
  name: string;
  /** The hire date as saved (YYYY-MM-DD), to offer only paydays they could have worked. */
  hireDate?: string | null;
  wageUnit?: 'hourly' | 'salary';
  /** The starting wage as saved, as typed money text. */
  wage?: string | null;
};

const words = (name: string): string[] => name.toLowerCase()
  .replace(/[^\p{L}\p{N}\s'-]/gu, ' ').split(/\s+/).filter(Boolean);

/**
 * Whether two typed names are the same person: "same" when only spacing,
 * capitals or punctuation differ, "maybe" when the first and last names match
 * but a middle name or initial doesn't ("Alex M. Cruz" and "Alex Cruz").
 */
export function nameMatch(a: string, b: string): 'same' | 'maybe' | null {
  const x = words(a);
  const y = words(b);
  if (!x.length || !y.length) return null;
  if (x.join(' ') === y.join(' ')) return 'same';
  if (x.length > 1 && y.length > 1 && x[0] === y[0] && x[x.length - 1] === y[y.length - 1]) return 'maybe';
  return null;
}

/** The row for this name, preferring an exact match over a maybe. */
export function findByName<T extends { name?: string }>(rows: T[], name: string): T | undefined {
  return rows.find(row => nameMatch(row.name || '', name) === 'same')
    ?? rows.find(row => nameMatch(row.name || '', name) === 'maybe');
}

type SavedHire = {
  first_name: string; last_name: string; hire_date?: string | null;
  employment_type: string; salary_type?: string | null; pay_rate?: number | string | null;
};

/**
 * What to carry after a client saves someone new: only a hire now waiting for
 * the firm's approval (its new-hire request, not a W-4 or other request), with
 * the name, hire date and the pay just saved. A wage goes only when the New
 * hire row means the same thing (hourly, or a yearly salary); otherwise the
 * manager types it there.
 */
export function newHireLinkAfterSave(request: { request_kind: string; status: string } | null | undefined, form: SavedHire): NewHireLink | null {
  if (request?.request_kind !== 'create' || request.status !== 'pending') return null;
  const name = [form.first_name, form.last_name].map(part => part.trim()).filter(Boolean).join(' ');
  if (!name) return null;
  const hireDate = form.hire_date || null;
  const rate = Number(form.pay_rate) > 0 ? Number(form.pay_rate).toFixed(2) : null;
  if (form.employment_type === 'hourly') return { name, hireDate, wageUnit: 'hourly', wage: rate };
  if (form.employment_type === 'salary') return { name, hireDate, wageUnit: 'salary', wage: form.salary_type === 'annual' ? rate : null };
  return { name, hireDate };
}
