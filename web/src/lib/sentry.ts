import * as Sentry from '@sentry/react';
import type { Breadcrumb, BrowserOptions, ErrorEvent, EventHint } from '@sentry/react';
import { currentSurface, isAssistedW4Path, type AnalyticsSurface } from '@/lib/analytics';

export interface SentryEnv {
  VITE_SENTRY_DSN?: string;
  VITE_APP_SURFACE?: string;
  VITE_DEPLOYMENT_ENV?: string;
  MODE?: string;
}

export interface SentryGateOptions {
  env?: SentryEnv;
  hostname?: string;
  pathname?: string;
}

const REDACTED = '[REDACTED]';
const SSN_PATTERN = /\b\d{3}-?\d{2}-?\d{4}\b/g;
const EIN_PATTERN = /\b\d{2}-\d{7}\b/g;
const LONG_DIGIT_PATTERN = /\b\d{8,17}\b/g;

const SENSITIVE_KEY_PATTERN =
  /^(?:ssn|tin|ein|fein|tax_id|routing_number|account_number|bank_account|gross_pay|net_pay|wages|hourly_rate|salary|authorization|cookie|set-cookie|password|passwd|secret|token|email|first_name|last_name|full_name|phone)$/i;

const BREADCRUMB_URL_KEYS = new Set(['url', 'from', 'to']);
const BREADCRUMB_DROPPED_KEYS = new Set([
  'headers',
  'request_headers',
  'response_headers',
  'body',
  'request_body',
  'response_body',
  'cookies',
]);

export function isLocalHostname(hostname: string): boolean {
  const normalized = hostname.trim().toLowerCase().replace(/\.$/, '');
  return (
    normalized === 'localhost' ||
    normalized === '127.0.0.1' ||
    normalized === '::1' ||
    normalized === '[::1]' ||
    normalized.endsWith('.localhost')
  );
}

export function shouldEnableSentry(options: SentryGateOptions = {}): boolean {
  const env = options.env ?? (import.meta.env as SentryEnv);
  const dsn = env.VITE_SENTRY_DSN?.trim();
  const mode = env.MODE ?? '';
  const deploymentEnv = env.VITE_DEPLOYMENT_ENV?.trim();
  const hostname =
    options.hostname ?? (typeof window !== 'undefined' ? window.location?.hostname ?? '' : '');
  const pathname =
    options.pathname ?? (typeof window !== 'undefined' ? window.location?.pathname ?? '' : '');

  if (!dsn) return false;
  if (mode === 'test') return false;
  if (deploymentEnv === 'local') return false;
  if (!hostname.trim() || isLocalHostname(hostname)) return false;
  if (isAssistedW4Path(pathname)) return false;

  return true;
}

export function redactSensitiveText(value: string): string {
  return value
    .replace(SSN_PATTERN, REDACTED)
    .replace(EIN_PATTERN, REDACTED)
    .replace(LONG_DIGIT_PATTERN, REDACTED);
}

export function stripUrlQuery(rawUrl: string): string {
  const withoutQuery = rawUrl.split(/[?#]/, 1)[0] ?? '';
  return redactSensitiveText(withoutQuery);
}

function scrubUnknown(value: unknown, depth = 0): unknown {
  if (depth > 8) return REDACTED;
  if (typeof value === 'string') return redactSensitiveText(value);
  if (Array.isArray(value)) return value.map((item) => scrubUnknown(item, depth + 1));
  if (value && typeof value === 'object') {
    const out: Record<string, unknown> = {};
    for (const [key, entry] of Object.entries(value as Record<string, unknown>)) {
      if (SENSITIVE_KEY_PATTERN.test(key)) {
        out[key] = REDACTED;
      } else {
        out[key] = scrubUnknown(entry, depth + 1);
      }
    }
    return out;
  }
  return value;
}

export function createBeforeBreadcrumb(): (breadcrumb: Breadcrumb) => Breadcrumb | null {
  return (breadcrumb) => {
    if (!breadcrumb) return null;
    if (breadcrumb.category === 'console' || breadcrumb.category?.startsWith('ui.')) {
      return null;
    }

    const next: Breadcrumb = { ...breadcrumb };
    if (typeof next.message === 'string') {
      next.message = redactSensitiveText(next.message);
    }

    if (next.data && typeof next.data === 'object') {
      const cleanedData: Record<string, unknown> = {};
      for (const [key, value] of Object.entries(next.data)) {
        if (BREADCRUMB_DROPPED_KEYS.has(key.toLowerCase())) continue;
        if (BREADCRUMB_URL_KEYS.has(key) && typeof value === 'string') {
          cleanedData[key] = stripUrlQuery(value);
        } else if (SENSITIVE_KEY_PATTERN.test(key)) {
          cleanedData[key] = REDACTED;
        } else {
          cleanedData[key] = scrubUnknown(value);
        }
      }
      next.data = cleanedData;
    }

    return next;
  };
}

export function createBeforeSend(options: { surface?: AnalyticsSurface } = {}): (
  event: ErrorEvent,
  hint?: EventHint,
) => ErrorEvent | null {
  const beforeBreadcrumb = createBeforeBreadcrumb();

  return (event) => {
    if (!event) return null;

    const surface = options.surface ?? currentSurface();
    const next: ErrorEvent = {
      ...event,
      tags: {
        ...event.tags,
        surface,
      },
    };

    // Never send personal identifiers or IP addresses in event.user.
    if (next.user) {
      const opaqueUser: Record<string, unknown> = {};
      if (next.user.id !== undefined) opaqueUser.id = scrubUnknown(next.user.id);
      if ('role' in next.user && next.user.role !== undefined) {
        opaqueUser.role = scrubUnknown(next.user.role);
      }
      if (Object.keys(opaqueUser).length > 0) {
        next.user = opaqueUser;
      } else {
        delete next.user;
      }
    }

    if (typeof next.message === 'string') {
      next.message = redactSensitiveText(next.message);
    }

    if (next.logentry) {
      next.logentry = {
        ...next.logentry,
        ...(typeof next.logentry.message === 'string'
          ? { message: redactSensitiveText(next.logentry.message) }
          : {}),
        ...(Array.isArray(next.logentry.params)
          ? { params: scrubUnknown(next.logentry.params) as unknown[] }
          : {}),
      };
    }

    if (next.exception?.values) {
      next.exception = {
        ...next.exception,
        values: next.exception.values.map((item) => ({
          ...item,
          ...(typeof item.value === 'string' ? { value: redactSensitiveText(item.value) } : {}),
        })),
      };
    }

    if (next.request) {
      const cleanedRequest: NonNullable<ErrorEvent['request']> = {};
      if (typeof next.request.url === 'string') {
        cleanedRequest.url = stripUrlQuery(next.request.url);
      }
      if (typeof next.request.method === 'string') {
        cleanedRequest.method = next.request.method;
      }
      next.request = cleanedRequest;
    }

    if (next.extra) {
      next.extra = scrubUnknown(next.extra) as ErrorEvent['extra'];
    }

    if (next.contexts) {
      next.contexts = scrubUnknown(next.contexts) as ErrorEvent['contexts'];
    }

    if (Array.isArray(next.breadcrumbs)) {
      next.breadcrumbs = next.breadcrumbs
        .map((crumb) => beforeBreadcrumb(crumb))
        .filter((crumb): crumb is Breadcrumb => crumb !== null);
    }

    return next;
  };
}

export function buildSentryConfig(options: {
  env?: SentryEnv;
  surface?: AnalyticsSurface;
} = {}): BrowserOptions {
  const env = options.env ?? (import.meta.env as SentryEnv);
  const surface = options.surface ?? currentSurface(env);
  const dsn = env.VITE_SENTRY_DSN?.trim();
  const environment = env.VITE_DEPLOYMENT_ENV?.trim() || env.MODE?.trim() || 'production';

  return {
    dsn,
    environment,
    // In @sentry/react v11, `dataCollection` replaces `sendDefaultPii` and defaults
    // categories to true; explicitly disable every data collection category.
    dataCollection: {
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
    },
    tracesSampleRate: 0,
    replaysSessionSampleRate: 0,
    replaysOnErrorSampleRate: 0,
    tracePropagationTargets: [],
    initialScope: {
      tags: { surface },
    },
    integrations: (defaults) =>
      defaults
        .filter(
          (integration) =>
            integration.name !== 'Console' &&
            integration.name !== 'Breadcrumbs' &&
            integration.name !== 'Replay',
        )
        .concat(Sentry.breadcrumbsIntegration({ dom: false })),
    beforeSend: createBeforeSend({ surface }),
    beforeBreadcrumb: createBeforeBreadcrumb(),
    beforeSendLog: () => null,
  };
}

let initialized = false;

export function initSentry(options: SentryGateOptions & {
  surface?: AnalyticsSurface;
  client?: Pick<typeof Sentry, 'init'>;
} = {}): boolean {
  const isCustomCall = Boolean(options.client || options.env || options.hostname !== undefined || options.pathname !== undefined);

  if (!isCustomCall && initialized) {
    return true;
  }

  if (!shouldEnableSentry(options)) {
    return false;
  }

  const targetClient = options.client ?? Sentry;
  const config = buildSentryConfig({ env: options.env, surface: options.surface });
  targetClient.init(config);

  if (!isCustomCall) {
    initialized = true;
  }
  return true;
}

export { Sentry };
