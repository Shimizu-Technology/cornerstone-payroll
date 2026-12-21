// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import type { ReactNode } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';

const { mounted } = vi.hoisted(() => ({ mounted: vi.fn() }));

vi.mock('@/services/w9-digital', async () => {
  const actual = await vi.importActual<typeof import('@/services/w9-digital')>('@/services/w9-digital');
  return {
    ...actual,
    publicW9Api: {
      exchange: vi.fn(() => new Promise(() => undefined)),
      sendOtp: vi.fn(),
      verifyOtp: vi.fn(),
      notMeantForMe: vi.fn(),
      recordStep: vi.fn(),
      preview: vi.fn(),
      sign: vi.fn(),
    },
  };
});

// The staff shell: if any of it mounts for the W-9 link, it can remount the page.
vi.mock('@/contexts/AuthContext', async () => {
  const actual = await vi.importActual<typeof import('@/contexts/AuthContext')>('@/contexts/AuthContext');
  return {
    ...actual,
    AuthProvider: ({ children }: { children: ReactNode }) => {
      mounted('auth');
      return children;
    },
  };
});
vi.mock('@/contexts/CompanyContext', async () => {
  const actual = await vi.importActual<typeof import('@/contexts/CompanyContext')>('@/contexts/CompanyContext');
  return {
    ...actual,
    CompanyProvider: ({ children }: { children: ReactNode }) => {
      mounted('company');
      return children;
    },
  };
});

beforeEach(() => {
  mounted.mockClear();
  // A staff browser that remembers the last company it worked in.
  localStorage.setItem('activeCompanyId', '7');
  window.history.replaceState(null, '', '/w9#t=synthetic-link-token');
});

afterEach(() => {
  cleanup();
  localStorage.clear();
});

it('opens the W-9 link with its own token when the browser remembers a staff company', async () => {
  const { publicW9Api } = await import('@/services/w9-digital');
  const { default: App } = await import('./App');
  render(<App />);

  await waitFor(() => expect(publicW9Api.exchange).toHaveBeenCalledWith('synthetic-link-token'));
  expect(await screen.findByText('Opening your Form W-9 link…', { exact: false })).toBeTruthy();
  expect(screen.queryByText('Open the link in your email again to continue.')).toBeNull();
  expect(window.location.hash).toBe('');
  expect(mounted).not.toHaveBeenCalled();
});
