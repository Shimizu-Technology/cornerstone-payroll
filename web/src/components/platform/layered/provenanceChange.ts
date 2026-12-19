import type { LayeredSetting } from '@/services/operating-profile';

const same = (left: unknown, right: unknown) => JSON.stringify(left) === JSON.stringify(right);

export type ProvenanceChange = { kind: 'reset'; key: string } | { kind: 'adopt' };

/** The settings a change touches: a reset takes the whole option (the overtime pair resets together); adopting takes every one. */
export function settingsFor(change: ProvenanceChange, settings: LayeredSetting[]): LayeredSetting[] {
  if (change.kind === 'adopt') return settings;
  const option = settings.find((setting) => setting.key === change.key)?.option_key;
  return settings.filter((setting) => setting.option_key === option);
}

/** Whether a change would move a pay value, so it can't apply to pay already calculated. */
export function changesPay(rows: LayeredSetting[]): boolean {
  return rows.some((row) => row.pay_calc && !same(row.value, row.inherited_value));
}
