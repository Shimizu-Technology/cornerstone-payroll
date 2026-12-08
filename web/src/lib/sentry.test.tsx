// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { Breadcrumb, ErrorEvent } from '@sentry/react';
import {
  buildSentryConfig,
  createBeforeBreadcrumb,
  createBeforeSend,
  initSentry,
  isLocalHostname,
  redactSensitiveText,
  shouldEnableSentry,
  stripUrlQuery,
} from './sentry';

const SYNTHETIC_DSN = 'https://syntheticpublickey@o0.ingest.us.sentry.io/0';

afterEach(() => {
  vi.unstubAllEnvs();
  vi.restoreAllMocks();
});

describe('Sentry initialization gating', () => {
  it('does not initialize without VITE_SENTRY_DSN', () => {
    const init = vi.fn();
    expect(
      initSentry({
        env: { MODE: 'production', VITE_DEPLOYMENT_ENV: 'production' },
        hostname: 'payroll.shimizu-technology.com',
        pathname: '/app',
        client: { init },
      }),
    ).toBe(false);
    expect(init).not.toHaveBeenCalled();
  });

  it('does not initialize in test mode even with a DSN and production hostname', () => {
    const init = vi.fn();
    expect(
      initSentry({
        env: {
          VITE_SENTRY_DSN: SYNTHETIC_DSN,
          MODE: 'test',
          VITE_DEPLOYMENT_ENV: 'production',
        },
        hostname: 'payroll.shimizu-technology.com',
        pathname: '/app',
        client: { init },
      }),
    ).toBe(false);
    expect(init).not.toHaveBeenCalled();
  });

  it.each(['localhost', '127.0.0.1', '::1', '[::1]', 'payroll.cornerstone.localhost'])(
    'does not initialize on local hostname %s',
    (hostname) => {
      expect(isLocalHostname(hostname)).toBe(true);
      expect(
        shouldEnableSentry({
          env: {
            VITE_SENTRY_DSN: SYNTHETIC_DSN,
            MODE: 'production',
            VITE_DEPLOYMENT_ENV: 'production',
          },
          hostname,
          pathname: '/app',
        }),
      ).toBe(false);
    },
  );

  it('does not initialize in local deployment mode or on /assisted-w4', () => {
    expect(
      shouldEnableSentry({
        env: {
          VITE_SENTRY_DSN: SYNTHETIC_DSN,
          MODE: 'production',
          VITE_DEPLOYMENT_ENV: 'local',
        },
        hostname: 'payroll.shimizu-technology.com',
        pathname: '/app',
      }),
    ).toBe(false);

    expect(
      shouldEnableSentry({
        env: {
          VITE_SENTRY_DSN: SYNTHETIC_DSN,
          MODE: 'production',
          VITE_DEPLOYMENT_ENV: 'production',
        },
        hostname: 'payroll.shimizu-technology.com',
        pathname: '/assisted-w4',
      }),
    ).toBe(false);
  });

  it('initializes with strict privacy config when DSN is set outside test and localhost', () => {
    const init = vi.fn();
    const ok = initSentry({
      env: {
        VITE_SENTRY_DSN: SYNTHETIC_DSN,
        VITE_APP_SURFACE: 'employee',
        VITE_DEPLOYMENT_ENV: 'production',
        MODE: 'production',
      },
      hostname: 'portal.shimizu-technology.com',
      pathname: '/pay',
      client: { init },
    });

    expect(ok).toBe(true);
    expect(init).toHaveBeenCalledTimes(1);

    const options = buildSentryConfig({
      env: {
        VITE_SENTRY_DSN: SYNTHETIC_DSN,
        VITE_APP_SURFACE: 'employee',
        VITE_DEPLOYMENT_ENV: 'production',
        MODE: 'production',
      },
    });
    expect(options.dsn).toBe(SYNTHETIC_DSN);
    expect(options.tracesSampleRate).toBe(0);
    expect(options.replaysSessionSampleRate).toBe(0);
    expect(options.replaysOnErrorSampleRate).toBe(0);
    expect(options.dataCollection).toEqual({
      userInfo: false,
      cookies: false,
      httpHeaders: { request: false, response: false },
      httpBodies: [],
      urlQueryParams: false,
      graphQL: { document: false, variables: false },
      genAI: { inputs: false, outputs: false },
      mcp: { inputs: false, outputs: false },
      databaseQueryData: false,
      queues: false,
      stackFrameVariables: false,
    });

    const filteredIntegrations =
      typeof options.integrations === 'function'
        ? options.integrations([
            { name: 'Console' },
            { name: 'Breadcrumbs' },
            { name: 'Replay' },
            { name: 'GlobalHandlers' },
          ])
        : [];
    const names = filteredIntegrations.map((integration) => integration.name);
    expect(names).not.toContain('Console');
    expect(names).not.toContain('Replay');
    expect(names).toContain('Breadcrumbs');
    expect(names).toContain('GlobalHandlers');
  });
});

describe('Sentry scrubbing hooks', () => {
  it('redacts SSNs, EINs, and 8-17 digit runs while preserving ordinary messages', () => {
    const redacted = redactSensitiveText(
      'Rejected SSN 123-45-6789 (raw 123456789), EIN 12-3456789, routing 121000358, account 000123456789',
    );
    expect(redacted).not.toContain('123-45-6789');
    expect(redacted).not.toContain('123456789');
    expect(redacted).not.toContain('12-3456789');
    expect(redacted).not.toContain('121000358');
    expect(redacted).not.toContain('000123456789');
    expect(redacted).toContain('[REDACTED]');

    const ordinary = 'Failed to load pay run 42 (HTTP 502) for 2026-12';
    expect(redactSensitiveText(ordinary)).toBe(ordinary);
  });

  it('strips query strings and fragments from URLs', () => {
    expect(stripUrlQuery('https://payroll.shimizu-technology.com/employees/42?ssn=123-45-6789#token=abc')).toBe(
      'https://payroll.shimizu-technology.com/employees/42',
    );
  });

  it('scrubs event messages, exception values, request URL/headers, extra, user, and tags surface in beforeSend', () => {
    const beforeSend = createBeforeSend({ surface: 'staff' });
    const event: ErrorEvent = {
      type: undefined,
      message: 'Failed for SSN 123-45-6789 and routing 121000358',
      exception: {
        values: [
          {
            type: 'Error',
            value: 'EIN 12-3456789 failed validation for account 998877665544',
          },
        ],
      },
      request: {
        url: 'https://payroll.shimizu-technology.com/api/v1/employees?ssn=123-45-6789&token=secret',
        method: 'GET',
        headers: {
          Authorization: 'Bearer synthetic-jwt',
          Cookie: '_session=synthetic',
        },
        query_string: 'ssn=123-45-6789',
        cookies: { _session: 'synthetic' },
        data: { routing_number: '121000358' },
      },
      user: {
        id: 'usr_opaque_1',
        email: 'person@example.test',
        username: 'person',
        ip_address: '203.0.113.10',
      },
      extra: {
        routing_number: '121000358',
        detail: 'SSN 123-45-6789',
        pay_run_id: 42,
      },
      breadcrumbs: [
        { category: 'console', message: 'should be dropped' },
        { category: 'ui.click', message: 'should be dropped' },
        {
          category: 'fetch',
          message: 'Fetch failed for 12-3456789',
          data: {
            url: 'https://api.example.test/pay_runs/42?ein=12-3456789',
            headers: { Authorization: 'Bearer secret' },
            status_code: 500,
          },
        },
      ],
    };

    const scrubbed = beforeSend(event);
    expect(scrubbed).not.toBeNull();
    expect(scrubbed?.tags?.surface).toBe('staff');
    expect(scrubbed?.message).not.toContain('123-45-6789');
    expect(scrubbed?.message).not.toContain('121000358');
    expect(scrubbed?.exception?.values?.[0]?.value).not.toContain('12-3456789');
    expect(scrubbed?.exception?.values?.[0]?.value).not.toContain('998877665544');
    expect(scrubbed?.request).toEqual({
      url: 'https://payroll.shimizu-technology.com/api/v1/employees',
      method: 'GET',
    });
    expect(scrubbed?.request?.headers).toBeUndefined();
    expect(scrubbed?.user).toEqual({ id: 'usr_opaque_1' });
    expect(scrubbed?.extra).toEqual({
      routing_number: '[REDACTED]',
      detail: 'SSN [REDACTED]',
      pay_run_id: 42,
    });
    expect(scrubbed?.breadcrumbs).toHaveLength(1);
    expect(scrubbed?.breadcrumbs?.[0]?.data).toEqual({
      url: 'https://api.example.test/pay_runs/42',
      status_code: 500,
    });
  });

  it('drops DOM and console breadcrumbs and strips query strings from fetch/xhr breadcrumbs in beforeBreadcrumb', () => {
    const beforeBreadcrumb = createBeforeBreadcrumb();

    expect(beforeBreadcrumb({ category: 'console', message: 'debug' })).toBeNull();
    expect(beforeBreadcrumb({ category: 'ui.click', message: 'button' })).toBeNull();

    const xhrCrumb: Breadcrumb = {
      category: 'xhr',
      message: 'Failed with SSN 123-45-6789 and routing 121000358',
      data: {
        url: 'https://api.example.test/v1/w4?ssn=123-45-6789&code=abc',
        request_headers: { Authorization: 'Bearer secret' },
        status_code: 502,
      },
    };
    const cleaned = beforeBreadcrumb(xhrCrumb);
    expect(cleaned).not.toBeNull();
    expect(cleaned?.message).not.toContain('123-45-6789');
    expect(cleaned?.message).not.toContain('121000358');
    expect(cleaned?.data).toEqual({
      url: 'https://api.example.test/v1/w4',
      status_code: 502,
    });
  });
});
