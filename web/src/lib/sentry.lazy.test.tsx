// @vitest-environment jsdom
import { readdirSync, readFileSync, statSync } from 'node:fs';
import path from 'node:path';
import { cleanup, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { useState } from 'react';
import { afterEach, describe, expect, it, vi } from 'vitest';

const sdk = vi.hoisted(() => ({
  init: vi.fn(),
  captureException: vi.fn(),
  captureReactException: vi.fn(),
  breadcrumbsIntegration: vi.fn(() => ({ name: 'Breadcrumbs' })),
  loads: 0,
}));
vi.mock('./sentry-sdk', () => {
  sdk.loads += 1;
  return sdk;
});

import { ErrorBoundary } from '@/components/ErrorBoundary';
import { attachSentrySdk, captureBoundaryError, captureException, initSentry } from './sentry';

const DSN = 'https://syntheticpublickey@o0.ingest.us.sentry.io/0';
const production = { VITE_DEPLOYMENT_ENV: 'production', MODE: 'production', VITE_APP_SURFACE: 'staff' };

afterEach(() => {
  cleanup();
  attachSentrySdk(null);
  vi.clearAllMocks();
});

describe('Sentry loads only when it is enabled', () => {
  it('loads nothing and reports nothing without a DSN, as in production today', async () => {
    expect(initSentry({ env: production, hostname: 'payroll.shimizu-technology.com', pathname: '/app', hasSupportToken: false })).toBe(false);
    captureException(new Error('dropped'));
    captureBoundaryError(new Error('dropped'), '\n    at Thrower', true);
    await Promise.resolve();
    expect(sdk.loads).toBe(0);
    expect(sdk.captureException).not.toHaveBeenCalled();
    expect(sdk.captureReactException).not.toHaveBeenCalled();
  });

  it('loads the SDK with a DSN, initializes it with the scrubbing config, then sends what was reported while it loaded', async () => {
    expect(initSentry({ env: { ...production, VITE_SENTRY_DSN: DSN }, hostname: 'payroll.shimizu-technology.com', pathname: '/app', hasSupportToken: false })).toBe(true);
    captureException(new Error('while loading'));

    await vi.waitFor(() => expect(sdk.init).toHaveBeenCalledTimes(1));
    const config = sdk.init.mock.calls[0][0];
    expect(config.dsn).toBe(DSN);
    expect(typeof config.beforeSend).toBe('function');
    expect(config.replaysSessionSampleRate).toBe(0);
    expect(config.integrations([{ name: 'Replay' }, { name: 'Console' }]).map((i: { name: string }) => i.name)).toEqual(['Breadcrumbs']);
    expect(sdk.breadcrumbsIntegration).toHaveBeenCalledWith({ dom: false });
    expect(sdk.captureException).toHaveBeenCalledWith(new Error('while loading'), undefined);

    captureBoundaryError(new Error('after load'), '\n    at Thrower', true);
    expect(sdk.captureReactException).toHaveBeenCalledWith(new Error('after load'), { componentStack: '\n    at Thrower' },
      { mechanism: { handled: true, type: 'auto.function.react.error_boundary' } });
  });

  it.each([
    ['a local host', { hostname: 'localhost', hasSupportToken: false }],
    ['a support view', { hostname: 'payroll.shimizu-technology.com', hasSupportToken: true }],
  ])('never loads it on %s, even with a DSN', async (_label, where) => {
    const loadsBefore = sdk.loads;
    expect(initSentry({ env: { ...production, VITE_SENTRY_DSN: DSN }, pathname: '/app', ...where })).toBe(false);
    await Promise.resolve();
    expect(sdk.loads).toBe(loadsBefore);
  });
});

describe('ErrorBoundary without Sentry', () => {
  function Thrower({ thrown }: { thrown: unknown }): never {
    throw thrown;
  }

  it('shows the fallback, tells onError, and recovers when reset', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    const onError = vi.fn();
    function Harness() {
      const [broken, setBroken] = useState(true);
      return (
        <ErrorBoundary onError={onError} fallback={({ error, resetError }) => (
          <button type="button" onClick={() => { setBroken(false); resetError(); }}>{`Failed: ${(error as Error).message}`}</button>
        )}>
          {broken ? <Thrower thrown={new Error('render failed')} /> : <p>Recovered</p>}
        </ErrorBoundary>
      );
    }
    render(<Harness />);

    await userEvent.click(screen.getByRole('button', { name: 'Failed: render failed' }));
    expect(screen.getByText('Recovered')).toBeTruthy();
    expect(onError).toHaveBeenCalledWith(new Error('render failed'), expect.stringContaining('Thrower'));
    expect(sdk.captureReactException).not.toHaveBeenCalled();
  });

  it('shows the fallback even for a thrown non-error value', () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    render(<ErrorBoundary fallback={<p>Something went wrong</p>}><Thrower thrown={null} /></ErrorBoundary>);
    expect(screen.getByText('Something went wrong')).toBeTruthy();
  });
});

// Both surfaces: a static import of the Sentry runtime anywhere but
// lib/sentry-sdk.ts would put the SDK back in the first download.
describe('only lib/sentry-sdk.ts imports the Sentry runtime', () => {
  const src = path.resolve(__dirname, '..');
  function files(dir: string): string[] {
    return readdirSync(dir).flatMap((name) => {
      const full = path.join(dir, name);
      return statSync(full).isDirectory() ? files(full) : [full];
    });
  }

  it('has no other runtime import of @sentry', () => {
    const offenders = files(src)
      .filter((file) => /\.(ts|tsx)$/.test(file) && !/\.test\.tsx?$/.test(file))
      .map((file) => path.relative(src, file).split(path.sep).join('/'))
      .filter((file) => file !== 'lib/sentry-sdk.ts')
      .filter((file) => /^\s*import\s+(?!type\b)[^;]*from\s+'@sentry\//m.test(readFileSync(path.join(src, file), 'utf8')));
    expect(offenders).toEqual([]);
  });
});
