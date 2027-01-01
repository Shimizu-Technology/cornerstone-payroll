import { expect, it } from 'vitest';
import { hoursSourceLabel } from './importSources';

it('names where hours came from, never the key stored with them', () => {
  expect(hoursSourceLabel('mosa_revel')).not.toMatch(/mosa/i);
  for (const key of ['mosa_revel', 'cornerstone_workbook', 'connected_app', 'manual', 'salaried_only']) {
    expect(hoursSourceLabel(key)).not.toContain('_');
  }
});
