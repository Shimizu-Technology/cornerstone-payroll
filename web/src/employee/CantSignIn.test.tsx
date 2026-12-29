// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it } from 'vitest';
import { brandFrom } from './brand';
import { BrandContext } from './contexts';
import { CantSignIn } from './help';

afterEach(cleanup);

const base = { name: 'Harbor Finch Kitchen', logo_url: null, primary_color: null, accent_color: null };

it('before sign-in, says what to do about a forgotten password or a lost phone', () => {
  render(<BrandContext.Provider value={brandFrom(base)}><CantSignIn /></BrandContext.Provider>);
  const text = screen.getByText("Can't sign in?").closest('details')?.textContent ?? '';
  expect(text).toContain("Forgot your password? Choose Forgot password? on the sign-in screen and we'll email you a code.");
  expect(text).toContain('Lost the phone your two-step codes go to? Sign in with one of your backup codes.');
  expect(text).not.toContain('phone number');
});

it('names the phone sign-in rule where the employer has phone sign-in', () => {
  render(<BrandContext.Provider value={brandFrom({ ...base, phone_sign_in: true })}><CantSignIn /></BrandContext.Provider>);
  expect(screen.getByText(/Sign in with your phone number\? There's no password reset by text\. Ask your manager at Harbor Finch Kitchen for a new sign-up code\./)).toBeTruthy();
});
