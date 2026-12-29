// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, expect, it } from 'vitest';
import { brandFrom } from './brand';
import { BrandContext } from './contexts';
import { CantSignIn } from './help';

afterEach(cleanup);

const base = { name: 'Harbor Finch Kitchen', logo_url: null, primary_color: null, accent_color: null };

it('before sign-in, says what to do about a forgotten password or a lost phone', () => {
  render(<BrandContext.Provider value={brandFrom(base)}><CantSignIn phoneOffered={false} /></BrandContext.Provider>);
  const text = screen.getByText("Can't sign in?").closest('details')?.textContent ?? '';
  expect(text).toContain("Forgot your password? Choose Forgot password? on the sign-in screen and we'll email you a code.");
  expect(text).toContain('Sign in with your email and lost the phone your two-step codes go to? Use one of your backup codes.');
  expect(text).not.toContain('phone number');
});

it('names the phone sign-in rule where the screen offers phone sign-in: no reset by text and no backup codes', () => {
  render(<BrandContext.Provider value={brandFrom({ ...base, phone_sign_in: true })}><CantSignIn phoneOffered /></BrandContext.Provider>);
  expect(screen.getByText("If you sign in with your phone number: there's no password reset by text, and backup codes don't work there. Ask your manager at Harbor Finch Kitchen for a new sign-up code.")).toBeTruthy();
});

it('on the shared address names no company', () => {
  render(<BrandContext.Provider value={brandFrom(null)}><CantSignIn phoneOffered /></BrandContext.Provider>);
  expect(screen.getByText("If you sign in with your phone number: there's no password reset by text, and backup codes don't work there. Ask your manager for a new sign-up code.")).toBeTruthy();
});
