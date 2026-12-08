// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { Breadcrumb, ErrorEvent } from '@sentry/react';
import { ApiError } from '@/services/api';
import {
  buildSentryConfig,
  createBeforeBreadcrumb,
  createBeforeSend,
  initSentry,
  isLocalHostname,
  isSensitiveKey,
  normalizeKey,
  redactSensitiveText,
  Sentry,
  shouldEnableSentry,
  stripUrlQuery,
} from './sentry';

const SYNTHETIC_DSN = 'https://syntheticpublickey@o0.ingest.us.sentry.io/0';

afterEach(() => {
  vi.unstubAllEnvs();
  vi.restoreAllMocks();
  window.history.replaceState({}, '', '/');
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

  it('does not initialize in local deployment mode, on /assisted-w4, or during support sessions', () => {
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

    const init = vi.fn();
    expect(
      initSentry({
        env: {
          VITE_SENTRY_DSN: SYNTHETIC_DSN,
          MODE: 'production',
          VITE_DEPLOYMENT_ENV: 'production',
        },
        hostname: 'payroll.shimizu-technology.com',
        pathname: '/app',
        hasSupportToken: true,
        client: { init },
      }),
    ).toBe(false);
    expect(init).not.toHaveBeenCalled();
  });

  it('initializes with strict privacy config when DSN is set outside test, localhost, and support sessions', () => {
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
      hasSupportToken: false,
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
  it('redacts prefixed, space-separated, 18+ digit, URL-encoded, and email shapes while preserving ordinary messages', () => {
    const raw = [
      'SSN 123-45-6789',
      'ssn123456789',
      'emp_123456789',
      'acct_123456789012',
      '123 45 6789',
      '12 3456789',
      '12-3456789',
      '123%2D45%2D6789',
      '123456789012345678',
      '12345678901234567890',
      'jane.doe+payroll@example.test',
      'alerts@sub.example.co.uk',
    ].join(' ');

    const redacted = redactSensitiveText(raw);

    for (const leaked of [
      '123-45-6789',
      '123456789',
      '123456789012',
      '123 45 6789',
      '12 3456789',
      '12-3456789',
      '123%2D45%2D6789',
      '123456789012345678',
      '12345678901234567890',
      'jane.doe+payroll@example.test',
      'alerts@sub.example.co.uk',
    ]) {
      expect(redacted).not.toContain(leaked);
    }
    expect(redacted).toContain('ssn[REDACTED]');
    expect(redacted).toContain('emp_[REDACTED]');
    expect(redacted).toContain('acct_[REDACTED]');

    const ordinary = 'Failed to load pay run 42 (HTTP 502) for 2026-12';
    expect(redactSensitiveText(ordinary)).toBe(ordinary);
  });

  it('matches sensitive keys case- and format-insensitively without redacting safe operational keys', () => {
    expect(normalizeKey('firstName')).toBe('first_name');
    expect(normalizeKey('Date-Of-Birth')).toBe('date_of_birth');
    expect(normalizeKey('SSNNumber')).toBe('ssn_number');

    for (const sensitive of [
      'name',
      'firstName',
      'last-name',
      'FULL_NAME',
      'streetAddress',
      'addressLine1',
      'dateOfBirth',
      'DOB',
      'pin',
      'kioskPin',
      'payRate',
      'rate',
      'amount',
      'paymentAmount',
      'bankName',
      'routing',
      'routingNumber',
      'account',
      'accountNumber',
      'bankAccount',
      'mobilePhone',
      'workEmail',
      'accessToken',
      'clientSecret',
      'userPassword',
      'contractorEin',
      'tin',
      'grossPay',
      'netPay',
      'w4DependentCredit',
      'emergencyContact',
      'storageKey',
    ]) {
      expect(isSensitiveKey(sensitive), `expected ${sensitive} to be sensitive`).toBe(true);
    }

    for (const safe of ['pay_run_id', 'company_id', 'status_code', 'detail', 'settings', 'surface', '__serialized__']) {
      expect(isSensitiveKey(safe), `expected ${safe} to stay readable`).toBe(false);
    }
  });

  it('strips query strings and fragments from URLs', () => {
    expect(stripUrlQuery('https://payroll.shimizu-technology.com/employees/42?ssn=123-45-6789#token=abc')).toBe(
      'https://payroll.shimizu-technology.com/employees/42',
    );
  });

  it('replaces ApiError messages and exception values with ApiError <status>', () => {
    const beforeSend = createBeforeSend({ surface: 'staff', hasSupportToken: false });
    const apiError = new ApiError(
      'Only Jane Doe can sign Form W-9',
      422,
      { signer: ['Jane Doe'] },
      { employeeName: 'Jane Doe' },
    );

    const event: ErrorEvent = {
      type: undefined,
      message: 'Only Jane Doe can sign Form W-9',
      exception: {
        values: [
          {
            type: 'ApiError',
            value: 'Only Jane Doe can sign Form W-9',
          },
        ],
      },
      extra: {
        __serialized__: {
          name: 'ApiError',
          message: 'Only Jane Doe can sign Form W-9',
          status: 422,
          details: { signer: ['Jane Doe'] },
          data: { employeeName: 'Jane Doe' },
        },
      },
    };

    const scrubbed = beforeSend(event, { originalException: apiError });
    expect(scrubbed).not.toBeNull();
    expect(scrubbed?.message).toBe('ApiError 422');
    expect(scrubbed?.exception?.values?.[0]?.value).toBe('ApiError 422');
    expect(JSON.stringify(scrubbed)).not.toContain('Jane Doe');
  });

  it('scrubs event messages, exception values, request URL/headers, nested extra/__serialized__, user, and tags in beforeSend', () => {
    const beforeSend = createBeforeSend({ surface: 'staff', hasSupportToken: false });
    const event: ErrorEvent = {
      type: undefined,
      message: 'Failed for SSN 123-45-6789, routing 121000358, and jane@example.test',
      exception: {
        values: [
          {
            type: 'Error',
            value: 'EIN 12-3456789 failed validation for acct_998877665544',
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
        __serialized__: {
          employee: {
            firstName: 'Jane',
            lastName: 'Doe',
            dateOfBirth: '1990-05-15',
            payRate: '45.00',
            bankName: 'Bank of Guam',
            nestedItems: [
              {
                'routing-number': '121000358',
                accountNumber: '000123456789',
                amount: '1500.00',
                company_id: 7,
              },
            ],
          },
        },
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
    expect(scrubbed?.message).not.toContain('jane@example.test');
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
      __serialized__: {
        employee: {
          firstName: '[REDACTED]',
          lastName: '[REDACTED]',
          dateOfBirth: '[REDACTED]',
          payRate: '[REDACTED]',
          bankName: '[REDACTED]',
          nestedItems: [
            {
              'routing-number': '[REDACTED]',
              accountNumber: '[REDACTED]',
              amount: '[REDACTED]',
              company_id: 7,
            },
          ],
        },
      },
    });
    expect(scrubbed?.breadcrumbs).toHaveLength(1);
    expect(scrubbed?.breadcrumbs?.[0]?.data).toEqual({
      url: 'https://api.example.test/pay_runs/42',
      status_code: 500,
    });
  });

  it('drops events and breadcrumbs dynamically on /assisted-w4 routes and during support sessions', () => {
    window.history.replaceState({}, '', '/app');
    const beforeSend = createBeforeSend({ surface: 'staff', hasSupportToken: false });
    const beforeBreadcrumb = createBeforeBreadcrumb({ hasSupportToken: false });

    const sampleEvent: ErrorEvent = { type: undefined, message: 'Ordinary error' };
    const sampleCrumb: Breadcrumb = { category: 'fetch', message: 'GET /api/v1/pay_runs' };

    expect(beforeSend(sampleEvent)).not.toBeNull();
    expect(beforeBreadcrumb(sampleCrumb)).not.toBeNull();

    // SPA navigation to /assisted-w4 after initialization must immediately drop events and breadcrumbs.
    window.history.replaceState({}, '', '/assisted-w4/sign');
    expect(beforeSend(sampleEvent)).toBeNull();
    expect(beforeBreadcrumb(sampleCrumb)).toBeNull();

    // Encoded assisted-w4 path is also dropped.
    window.history.replaceState({}, '', '/assisted-%774');
    expect(beforeSend(sampleEvent)).toBeNull();
    expect(beforeBreadcrumb(sampleCrumb)).toBeNull();

    // Back on /app, support session hooks still drop everything.
    window.history.replaceState({}, '', '/app');
    const supportBeforeSend = createBeforeSend({ surface: 'staff', hasSupportToken: true });
    const supportBeforeBreadcrumb = createBeforeBreadcrumb({ hasSupportToken: true });
    expect(supportBeforeSend(sampleEvent)).toBeNull();
    expect(supportBeforeBreadcrumb(sampleCrumb)).toBeNull();

    // Navigation breadcrumb pointing into /assisted-w4 is also dropped.
    expect(
      beforeBreadcrumb({
        category: 'navigation',
        data: { from: '/app', to: '/assisted-w4' },
      }),
    ).toBeNull();
  });

  it('drops DOM and console breadcrumbs and strips query strings from fetch/xhr breadcrumbs in beforeBreadcrumb', () => {
    const beforeBreadcrumb = createBeforeBreadcrumb({ hasSupportToken: false });

    expect(beforeBreadcrumb({ category: 'console', message: 'debug' })).toBeNull();
    expect(beforeBreadcrumb({ category: 'ui.click', message: 'button' })).toBeNull();

    const xhrCrumb: Breadcrumb = {
      category: 'xhr',
      message: 'Failed with ssn123456789, routing 121000358, and jane@example.test',
      data: {
        url: 'https://api.example.test/v1/w4?ssn=123-45-6789&code=abc',
        request_headers: { Authorization: 'Bearer secret' },
        firstName: 'Jane',
        status_code: 502,
      },
    };
    const cleaned = beforeBreadcrumb(xhrCrumb);
    expect(cleaned).not.toBeNull();
    expect(cleaned?.message).not.toContain('123456789');
    expect(cleaned?.message).not.toContain('121000358');
    expect(cleaned?.message).not.toContain('jane@example.test');
    expect(cleaned?.data).toEqual({
      url: 'https://api.example.test/v1/w4',
      firstName: '[REDACTED]',
      status_code: 502,
    });
  });

  it('drops the event or breadcrumb when scrubbing throws an exception', () => {
    const beforeSend = createBeforeSend({ surface: 'staff', hasSupportToken: false });
    const beforeBreadcrumb = createBeforeBreadcrumb({ hasSupportToken: false });

    const throwingExtra: Record<string, unknown> = {};
    Object.defineProperty(throwingExtra, 'boom', {
      enumerable: true,
      get() {
        throw new Error('scrubber exploded');
      },
    });

    expect(beforeSend({ type: undefined, message: 'SSN 123-45-6789', extra: throwingExtra })).toBeNull();
    expect(beforeBreadcrumb({ category: 'http', message: 'SSN 123-45-6789', data: throwingExtra })).toBeNull();
  });
});

describe('end-to-end BrowserClient envelope scrubbing', () => {
  function createRecordingClient(hookOverrides: { getPathname?: () => string } = {}) {
    const envelopes: string[] = [];
    const baseConfig = buildSentryConfig({
      env: {
        VITE_SENTRY_DSN: SYNTHETIC_DSN,
        VITE_APP_SURFACE: 'staff',
        VITE_DEPLOYMENT_ENV: 'production',
        MODE: 'production',
      },
      surface: 'staff',
      hasSupportToken: false,
      ...hookOverrides,
    });

    const client = new Sentry.BrowserClient({
      ...baseConfig,
      stackParser: Sentry.defaultStackParser,
      integrations: [],
      transport: (options) =>
        Sentry.createTransport(options, (request) => {
          const text =
            typeof request.body === 'string'
              ? request.body
              : new TextDecoder().decode(request.body);
          envelopes.push(text);
          return Promise.resolve({ statusCode: 200 });
        }),
    });

    return { client, envelopes };
  }

  it('transmits serialized envelopes containing none of the seeded sensitive values', async () => {
    window.history.replaceState({}, '', '/app/pay-runs?token=tok_secret_987654');
    const { client, envelopes } = createRecordingClient();
    const scope = new Sentry.Scope();
    scope.setClient(client);
    scope.setUser({
      id: 'usr_opaque_9',
      email: 'jane.doe@example.test',
      ip_address: '203.0.113.42',
    });
    scope.setExtras({
      noteLine:
        '123-45-6789 123 45 6789 ssn123456789 emp_123456789 12-3456789 12 3456789 acct_123456789012 12345678901234567890 jane.doe@example.test',
      __serialized__: {
        firstName: 'Jane Doe',
        bankName: 'Bank of Guam',
        dateOfBirth: '1990-05-15',
        payRate: '45.00',
        routingNumber: '121000358',
      },
    });
    scope.addBreadcrumb({
      category: 'fetch',
      message: 'POST failed for ssn123456789 jane.doe@example.test',
      data: {
        url: 'https://payroll.shimizu-technology.com/api/v1/w4?token=tok_secret_987654&ssn=123-45-6789',
        status_code: 422,
      },
    });

    const apiError = new ApiError(
      'Only Jane Doe can sign Form W-9',
      422,
      { signer: ['Jane Doe'] },
      { employeeName: 'Jane Doe' },
    );
    scope.captureException(apiError);

    const genericError = new Error(
      'Failed for ssn123456789 emp_123456789 acct_123456789012 123 45 6789 12 3456789 12345678901234567890 jane.doe@example.test',
    );
    scope.captureException(genericError);

    await client.flush(2000);

    expect(envelopes).toHaveLength(2);
    const combined = envelopes.join('\n');

    for (const leaked of [
      '123-45-6789',
      '123 45 6789',
      '123456789',
      '12-3456789',
      '12 3456789',
      '123456789012',
      '12345678901234567890',
      '121000358',
      'jane.doe@example.test',
      'Jane Doe',
      'Bank of Guam',
      '1990-05-15',
      '45.00',
      'tok_secret_987654',
      '203.0.113.42',
    ]) {
      expect(combined).not.toContain(leaked);
    }

    expect(envelopes[0]).toContain('ApiError 422');
    expect(envelopes[0]).toContain('"surface":"staff"');
    expect(envelopes[1]).toContain('[REDACTED]');
  });

  it('sends zero envelopes through BrowserClient when scrubbing throws', async () => {
    window.history.replaceState({}, '', '/app');
    const { client, envelopes } = createRecordingClient({
      getPathname: () => {
        throw new Error('scrubber boom');
      },
    });
    const scope = new Sentry.Scope();
    scope.setClient(client);

    scope.captureException(new Error('SSN 123-45-6789'));
    await client.flush(2000);

    expect(envelopes).toHaveLength(0);
  });
});
