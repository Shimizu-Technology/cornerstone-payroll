// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it } from 'vitest';
import { W4Selections } from './withholding';

afterEach(cleanup);

it('shows the Social Security number with only its last four digits visible', () => {
  render(<W4Selections entries={{}} ssnLast4="1234" />);
  expect(screen.getByText('***-**-1234', { exact: true })).toBeTruthy();
});
