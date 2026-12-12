/** @vitest-environment node */
import { afterEach, describe, expect, it, vi } from 'vitest';
import { build, type ConfigEnv, type UserConfig } from 'vite';
import viteConfig from '../../vite.config';
import { REAL_BUILD_TIMEOUT_MS } from '../test-support/timeouts';

const resolveConfig = viteConfig as (input: ConfigEnv) => UserConfig;

afterEach(() => vi.unstubAllEnvs());

interface SurfaceBuild {
  /** Every module that left code in any chunk. */
  modules: string[];
  /** Modules in the first download: the entry chunk, every chunk it statically imports (what Vite modulepreloads) and any script index.html names. */
  firstLoadModules: string[];
  code: string[];
  html: string;
  css: string;
}

async function buildSurface(): Promise<SurfaceBuild> {
  const chunks = new Map<string, { modules: string[]; imports: string[]; isEntry: boolean; code: string }>();
  let html = '';
  let css = '';
  await build({
    logLevel: 'silent',
    build: { write: false },
    plugins: [{
      name: 'collect-surface-modules',
      enforce: 'post',
      generateBundle(_options, bundle) {
        for (const entry of Object.values(bundle)) {
          if (entry.type === 'chunk') {
            // Count only modules that left code in the output, not ones tree-shaken to nothing.
            const rendered = Object.entries(entry.modules).filter(([, info]) => info.renderedLength > 0).map(([id]) => id);
            chunks.set(entry.fileName, { modules: rendered, imports: entry.imports, isEntry: entry.isEntry, code: entry.code });
          } else if (entry.fileName === 'index.html') {
            html = String(entry.source);
          } else if (entry.fileName.endsWith('.css')) {
            css += String(entry.source);
          }
        }
      },
    }],
  });
  const firstLoad = new Set<string>();
  const visit = (fileName: string): void => {
    if (firstLoad.has(fileName) || !chunks.has(fileName)) return;
    firstLoad.add(fileName);
    for (const imported of chunks.get(fileName)!.imports) visit(imported);
  };
  for (const [fileName, chunk] of chunks) if (chunk.isEntry) visit(fileName);
  for (const [, fileName] of html.matchAll(/(?:src|href)="\/(assets\/[^"]+\.js)"/g)) visit(fileName);
  return {
    modules: [...chunks.values()].flatMap((chunk) => chunk.modules),
    firstLoadModules: [...firstLoad].flatMap((fileName) => chunks.get(fileName)!.modules),
    code: [...chunks.values()].map((chunk) => chunk.code),
    html,
    css,
  };
}

// No Sentry DSN, as in production today: the SDK isn't in the first download,
// it is still built (its own chunk) for when a DSN is set, and replay, canvas
// replay and feedback aren't built at all.
function expectSentryOnDemand({ modules, firstLoadModules }: SurfaceBuild): void {
  expect(firstLoadModules).not.toContainEqual(expect.stringMatching(/node_modules\/@sentry\//));
  expect(modules).toContainEqual(expect.stringMatching(/node_modules\/@sentry\/core\//));
  expect(modules).not.toContainEqual(expect.stringMatching(/node_modules\/@sentry(?:-internal)?\/(?:replay|replay-canvas|feedback)\//));
}

describe('application surface build', () => {
  it.each(['', 'payroll', 'Staff', 'employee '])('rejects invalid surface %j', (surface) => {
    vi.stubEnv('VITE_APP_SURFACE', surface);
    expect(() => resolveConfig({ mode: 'test', command: 'serve' })).toThrow(/VITE_APP_SURFACE must be staff or employee/);
  });

  it('accepts App imports with and without the TSX extension', () => {
    vi.stubEnv('VITE_APP_SURFACE', 'employee');
    const aliases = resolveConfig({ mode: 'test', command: 'serve' }).resolve?.alias;
    const employeeAlias = Array.isArray(aliases) && aliases.find(({ find }) => find instanceof RegExp);
    expect(employeeAlias && './App'.match(employeeAlias.find)).toBeTruthy();
    expect(employeeAlias && './App.tsx'.match(employeeAlias.find)).toBeTruthy();
  });

  it('emits the employee entry without staff code, a service worker or dev-only code', async () => {
    // Vitest runs with NODE_ENV=test, which would build with import.meta.env.DEV on.
    vi.stubEnv('NODE_ENV', 'production');
    vi.stubEnv('VITE_APP_SURFACE', 'employee');
    vi.stubEnv('VITE_SENTRY_DSN', '');
    vi.stubEnv('DEPLOYMENT_ENV', 'production');
    vi.stubEnv('VITE_DEPLOYMENT_ENV', 'production');
    // A synthetic live key (base64 of "clerk.example.com$"), so this is the bundle a
    // real employee site ships, with Clerk in it, and not the no-key fallback.
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_live_Y2xlcmsuZXhhbXBsZS5jb20k');

    const surface = await buildSurface();
    const { modules, firstLoadModules, code, html, css } = surface;

    expect(modules).toContainEqual(expect.stringMatching(/\/src\/EmployeeApp\.tsx$/));
    expect(modules).toContainEqual(expect.stringMatching(/\/src\/employee\/api\.ts$/));
    expect(modules).toContainEqual(expect.stringMatching(/\/src\/employee\/ClerkAuth\.tsx$/));
    expect(modules).toContainEqual(expect.stringMatching(/node_modules\/@clerk\/react\//));
    // Staff entry, pages, API client, contexts and layout stay out; shared privacy-safe analytics is allowed.
    expect(modules).not.toContainEqual(expect.stringMatching(
      /\/src\/(?:main\.tsx|App\.tsx|pages\/|services\/|contexts\/|components\/(?:layout|routing|auth)\/)/,
    ));
    expect(modules).toContainEqual(expect.stringMatching(/\/src\/lib\/analytics\.ts$/));
    expect(modules).not.toContainEqual(expect.stringMatching(/\/src\/employee\/DevPreviewAuth\.tsx$/));

    // The first download on a phone is sign-in, the shell and Home (with Pay):
    // every other screen, the phone-number library and the kiosk load when opened.
    expect(firstLoadModules).toContainEqual(expect.stringMatching(/\/src\/employee\/pay\.tsx$/));
    expect(firstLoadModules).toContainEqual(expect.stringMatching(/\/src\/employee\/screens\.tsx$/));
    for (const deferred of [
      /\/src\/employee\/kiosk\//, /\/src\/employee\/kiosk\.tsx$/, /\/src\/employee\/(?:clock|schedule|work-lines|work-summary|myinfo|taxes|withholding|w4-form|signup|legal|help|security|time-only)\.tsx$/,
      /node_modules\/libphonenumber-js\//,
    ]) {
      expect(firstLoadModules).not.toContainEqual(expect.stringMatching(deferred));
      expect(modules).toContainEqual(expect.stringMatching(deferred));
    }

    expectSentryOnDemand(surface);

    const bundled = code.join('\n');
    expect(bundled).not.toMatch(/serviceWorker/);
    expect(bundled).not.toMatch(/dev-preview|previewViewAs|previewSignOutFails/);

    // Its own Tailwind root: employee styles in, staff-only styles out.
    expect(css).toContain('.emp-shell');
    expect(css).not.toMatch(/reports-tables|invoice-action-panel|cornerstone-sign-in/);

    expect(html).toContain('/assets/');
    expect(html).toContain('viewport-fit=cover');
    expect(html).toContain('<meta name="robots" content="noindex, nofollow" />');
    expect(html).not.toMatch(/manifest|og:image|application\/ld\+json|Guam-Native Payroll Software/);
  }, REAL_BUILD_TIMEOUT_MS);

  it('keeps Sentry out of the staff first download when no DSN is set', async () => {
    vi.stubEnv('NODE_ENV', 'production');
    vi.stubEnv('VITE_APP_SURFACE', 'staff');
    vi.stubEnv('DEPLOYMENT_ENV', 'production');
    vi.stubEnv('VITE_DEPLOYMENT_ENV', 'production');
    vi.stubEnv('VITE_AUTH_ENABLED', 'true');
    vi.stubEnv('VITE_SENTRY_DSN', '');
    vi.stubEnv('VITE_CLERK_PUBLISHABLE_KEY', 'pk_live_Y2xlcmsuZXhhbXBsZS5jb20k');

    const surface = await buildSurface();

    expect(surface.firstLoadModules).toContainEqual(expect.stringMatching(/\/src\/main\.tsx$/));
    expect(surface.firstLoadModules).toContainEqual(expect.stringMatching(/\/src\/components\/ErrorBoundary\.tsx$/));
    expectSentryOnDemand(surface);
  }, REAL_BUILD_TIMEOUT_MS);
});
