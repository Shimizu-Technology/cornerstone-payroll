import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import { firstSignInCopy } from '@/lib/clerkReverificationCopy';

// iPhones zoom into a focused field under 16px and stay zoomed. Clerk's code box takes focus before
// it has a size, so both apps set a floor that beats its inline font size.
describe('sign-in on a phone', () => {
  it.each(['index.css', 'employee/employee.css'])('%s keeps the code box at 16px or more', (file) => {
    const css = readFileSync(resolve(__dirname, '..', file), 'utf8');
    expect(css).toMatch(/input\[data-input-otp\]\s*\{\s*font-size:\s*max\(16px, var\(--root-height, 16px\)\) !important;/);
  });

  it.each(['App.tsx', 'pages/tax-portal/TaxPortalApp.tsx'])('%s keeps Clerk’s own windows at 16px or more, and the profile phone hidden', (file) => {
    expect(readFileSync(resolve(__dirname, '..', file), 'utf8')).toContain(
      "{ elements: { profileSection__phoneNumbers: { display: 'none' }, formFieldInput: { fontSize: 'max(16px, 1rem)' } } }",
    );
  });

  it('uses the first-time words on the staff and client site', () => {
    expect(readFileSync(resolve(__dirname, '../App.tsx'), 'utf8')).toMatch(/staffClerkLocalization = \{\s*\.\.\.firstSignInCopy,/);
  });

  it('says two codes are asked for the first time', () => {
    expect(firstSignInCopy.taskSetupMfa).toMatchObject({ start: { subtitle: expect.stringContaining('two codes') } });
  });
});
