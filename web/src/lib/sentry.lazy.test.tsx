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
import { attachSentrySdk, captureBoundaryError, captureException, clearPendingSentryReports, initSentry } from './sentry';

const DSN = 'https://syntheticpublickey@o0.ingest.us.sentry.io/0';
const production = { VITE_DEPLOYMENT_ENV: 'production', MODE: 'production', VITE_APP_SURFACE: 'staff' };

afterEach(() => {
  cleanup();
  attachSentrySdk(null);
  window.history.replaceState({}, '', '/');
  sdk.init.mockReset();
  sdk.captureException.mockReset();
  sdk.captureReactException.mockReset();
  vi.restoreAllMocks();
});

const enable = () => initSentry({ env: { ...production, VITE_SENTRY_DSN: DSN }, hostname: 'payroll.shimizu-technology.com', pathname: '/app', hasSupportToken: false });

describe('reports while Sentry loads', () => {
  it('drops what is waiting when the person signs out or changes in this tab', async () => {
    enable();
    captureException(new Error('from the last session'));
    clearPendingSentryReports();
    captureException(new Error('from this session'));
    await vi.waitFor(() => expect(sdk.init).toHaveBeenCalled());
    expect(sdk.captureException.mock.calls.map(([error]) => (error as Error).message)).toEqual(['from this session']);
  });

  it('keeps sending the rest when one queued report throws', async () => {
    sdk.captureException.mockImplementationOnce(() => { throw new Error('transport broke'); });
    enable();
    captureException(new Error('first'));
    captureException(new Error('second'));
    await vi.waitFor(() => expect(sdk.captureException).toHaveBeenCalledTimes(2));
    captureException(new Error('third'));
    expect(sdk.captureException).toHaveBeenCalledTimes(3);
  });

  it('turns reporting off quietly when the SDK fails to initialize', async () => {
    const unhandled = vi.fn();
    process.on('unhandledRejection', unhandled);
    try {
      sdk.init.mockImplementationOnce(() => { throw new Error('bad config'); });
      enable();
      captureException(new Error('queued'));
      await vi.waitFor(() => expect(sdk.init).toHaveBeenCalled());
      await new Promise((resolve) => setTimeout(resolve, 0));
      captureException(new Error('after the failure'));
      expect(sdk.captureException).not.toHaveBeenCalled();
      expect(unhandled).not.toHaveBeenCalled();
    } finally {
      process.off('unhandledRejection', unhandled);
    }
  });

  it('never queues or sends from assisted W-4 signing, the same rule as beforeSend', async () => {
    window.history.replaceState({}, '', '/assisted-w4');
    attachSentrySdk(sdk as unknown as Parameters<typeof attachSentrySdk>[0]);
    captureException(new Error('during signing'));
    captureBoundaryError(new Error('during signing'), '\n    at Thrower', true);
    expect(sdk.captureException).not.toHaveBeenCalled();
    expect(sdk.captureReactException).not.toHaveBeenCalled();
  });
});

describe('Sentry loads only when it is enabled', () => {
  it('loads nothing and reports nothing without a DSN, as in production today', async () => {
    const loadsBefore = sdk.loads;
    expect(initSentry({ env: production, hostname: 'payroll.shimizu-technology.com', pathname: '/app', hasSupportToken: false })).toBe(false);
    captureException(new Error('dropped'));
    captureBoundaryError(new Error('dropped'), '\n    at Thrower', true);
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(sdk.loads).toBe(loadsBefore);
    // The module is evaluated once per run, so init is the proof nothing started.
    expect(sdk.init).not.toHaveBeenCalled();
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
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(sdk.loads).toBe(loadsBefore);
    // The module is evaluated once per run, so init is the proof nothing started.
    expect(sdk.init).not.toHaveBeenCalled();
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

// Both surfaces: a static import of the Sentry runtime, or of the SDK module,
// anywhere but lib/sentry-sdk.ts would put the SDK back in the first download.
// lib/sentry.ts may only reach it through import('./sentry-sdk').
const SENTRY_RUNTIME_IMPORT = /^\s*(?:import|export)\s+(?!type\b)[^;]*?\bfrom\s*['"]@sentry\/|^\s*import\s*['"]@sentry\//m;
const SDK_MODULE_REFERENCE = /(^|[^(\w])['"](?:\.{1,2}\/(?:[\w-]+\/)*|@\/lib\/)sentry-sdk(?:\.ts)?['"]/m;

function importsSentryStatically(source: string): boolean {
  return SENTRY_RUNTIME_IMPORT.test(source) || SDK_MODULE_REFERENCE.test(source);
}

describe('only lib/sentry-sdk.ts imports the Sentry runtime', () => {
  const src = path.resolve(__dirname, '..');
  function files(dir: string): string[] {
    return readdirSync(dir).flatMap((name) => {
      const full = path.join(dir, name);
      return statSync(full).isDirectory() ? files(full) : [full];
    });
  }

  it.each([
    ["import * as Sentry from '@sentry/react';", true],
    ['import { init } from "@sentry/react";', true],
    ["import {\n  init,\n  captureException,\n} from '@sentry/browser';", true],
    ["export { init } from '@sentry/react';", true],
    ["export * from \"@sentry/react\";", true],
    ["import '@sentry/react';", true],
    ["import { init } from './sentry-sdk';", true],
    ['import * as sdk from "@/lib/sentry-sdk";', true],
    ["export { init } from '../lib/sentry-sdk';", true],
    ["import type { ErrorEvent } from '@sentry/react';", false],
    ["export type SentrySdk = typeof import('./sentry-sdk');", false],
    ["void import('./sentry-sdk').then((loaded) => loaded.init({}));", false],
    ["const label = 'sentry-sdk-ish';", false],
  ])('recognizes %j as a static import: %s', (source, expected) => {
    expect(importsSentryStatically(source)).toBe(expected);
  });

  it('has no other static import of the Sentry runtime or the SDK module', () => {
    const offenders = files(src)
      .filter((file) => /\.(ts|tsx)$/.test(file) && !/\.test\.tsx?$/.test(file))
      .map((file) => path.relative(src, file).split(path.sep).join('/'))
      .filter((file) => file !== 'lib/sentry-sdk.ts')
      .filter((file) => importsSentryStatically(readFileSync(path.join(src, file), 'utf8')));
    expect(offenders).toEqual([]);
  });
});
