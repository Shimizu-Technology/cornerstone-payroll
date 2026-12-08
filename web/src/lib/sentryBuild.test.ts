/** @vitest-environment node */
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { ConfigEnv, UserConfig } from 'vite';
import viteConfig from '../../vite.config';
import { contentSecurityPolicy, sentryOrigin } from '../../scripts/finalize-surface-dist.mjs';

const SYNTHETIC_DSN = 'https://syntheticpublickey@o0.ingest.us.sentry.io/0';

afterEach(() => {
  vi.unstubAllEnvs();
});

function collectPluginNames(plugins: UserConfig['plugins']): string[] {
  const names: string[] = [];
  const visit = (entry: unknown) => {
    if (!entry) return;
    if (Array.isArray(entry)) {
      entry.forEach(visit);
      return;
    }
    if (typeof entry === 'object' && 'name' in entry && typeof entry.name === 'string') {
      names.push(entry.name);
    }
  };
  visit(plugins);
  return names;
}

describe('Sentry build & CSP wiring', () => {
  const resolveConfig = viteConfig as (input: ConfigEnv) => UserConfig;

  it('leaves Vite build config unchanged and omits Sentry plugin without SENTRY_AUTH_TOKEN, and enables both with it', () => {
    vi.stubEnv('DEPLOYMENT_ENV', 'production');
    vi.stubEnv('VITE_DEPLOYMENT_ENV', 'production');
    vi.stubEnv('SENTRY_AUTH_TOKEN', '');

    const withoutToken = resolveConfig({ mode: 'production', command: 'build' });
    expect(withoutToken.build).toBeUndefined();
    expect(collectPluginNames(withoutToken.plugins).filter((name) => /sentry/i.test(name))).toEqual([]);

    vi.stubEnv('SENTRY_AUTH_TOKEN', 'synthetic-auth-token');
    vi.stubEnv('SENTRY_ORG', 'shimizu-technology');
    vi.stubEnv('SENTRY_PROJECT', 'cornerstone-web');

    const withToken = resolveConfig({ mode: 'production', command: 'build' });
    expect(withToken.build?.sourcemap).toBe('hidden');
    expect(collectPluginNames(withToken.plugins).filter((name) => /sentry/i.test(name)).length).toBeGreaterThan(0);
  });

  it('adds the exact Sentry ingest origin to connect-src only when VITE_SENTRY_DSN is set', () => {
    expect(sentryOrigin({})).toBeNull();
    expect(sentryOrigin({ VITE_SENTRY_DSN: SYNTHETIC_DSN, VITE_DEPLOYMENT_ENV: 'local' })).toBeNull();
    expect(sentryOrigin({ VITE_SENTRY_DSN: SYNTHETIC_DSN })).toBe('https://o0.ingest.us.sentry.io');
    expect(() => sentryOrigin({ VITE_SENTRY_DSN: 'https://key@evil.example.com/1' })).toThrow(/VITE_SENTRY_DSN/);

    const cspWithoutSentry = contentSecurityPolicy({
      apiOrigin: 'https://employee-api.example.test',
      clerkOrigin: 'https://clerk.shimizu-technology.com',
    });
    expect(cspWithoutSentry).not.toContain('sentry.io');

    const cspWithSentry = contentSecurityPolicy({
      apiOrigin: 'https://employee-api.example.test',
      clerkOrigin: 'https://clerk.shimizu-technology.com',
      sentry: 'https://o0.ingest.us.sentry.io',
    });
    expect(cspWithSentry).toContain('https://o0.ingest.us.sentry.io');
  });
});
