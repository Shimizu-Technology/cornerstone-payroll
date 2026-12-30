// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it } from 'vitest';
import { RoleGuide } from './RoleGuide';

afterEach(cleanup);

it('says who can make the year-end e-files, from the Client management rule', () => {
  render(<RoleGuide roles={[]} />);
  expect(screen.getByText('Who can make the year-end e-files')).toBeTruthy();
  expect(screen.getByText(/Organization Admins, and Managers on their assigned clients, make the W-2 and 1099 e-files \(drafts too\)/)).toBeTruthy();
  expect(screen.getByText(/An Accountant can do this only for a client where an administrator has granted Client management\./)).toBeTruthy();
});
