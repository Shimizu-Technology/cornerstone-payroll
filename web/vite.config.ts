/// <reference types="vitest/config" />
import { availableParallelism } from 'node:os'
import { assertDeploymentFlags, assertLocalBuild, assertStagingOrigin, stagingBrowserContainment } from './build/staging'
import { employeeIndexHtml } from './build/employee-html'
import { defineConfig, loadEnv, type UserConfig } from 'vite'
import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'
import { sentryVitePlugin } from '@sentry/vite-plugin'
import path from 'path'

// Vitest's default worker count is every CPU but one. On a developer machine that is
// also running other agents' test suites and builds, that oversubscribes the CPUs and
// ordinary tests then miss their timeouts although nothing is wrong. Unless the caller
// (CI sets VITEST_MAX_WORKERS) or the command line says otherwise, use half the CPUs.
function localTestWorkers(env: NodeJS.ProcessEnv): number | undefined {
  const inCi = Boolean(env.CI) && env.CI !== 'false' && env.CI !== '0'
  if (env.VITEST_MAX_WORKERS || inCi) return undefined
  return Math.max(1, Math.floor(availableParallelism() / 2))
}

// A test that renders a page, types with userEvent and awaits several mocked requests
// takes up to ~2s alone on an idle machine here. Vitest's 5s default leaves 2.5x for
// contention; busy machines were measured at 7-11x slower. Tests that do real work,
// such as Vite builds, set their own budget (src/test-support/timeouts.ts).
const ORDINARY_TEST_TIMEOUT_MS = 15_000

// https://vite.dev/config/
export default defineConfig(({ mode, command }): UserConfig => {
  const env = loadEnv(mode, process.cwd(), '')
  const surface = env.VITE_APP_SURFACE ?? 'staff'
  if (surface !== 'staff' && surface !== 'employee') {
    throw new Error('VITE_APP_SURFACE must be staff or employee')
  }
  assertDeploymentFlags(env, command === 'build' ? 'production' : mode)
  if (env.VITE_DEPLOYMENT_ENV === 'local' && command === 'build') assertLocalBuild(env)
  if (env.VITE_DEPLOYMENT_ENV === 'staging' && (mode !== 'test' || command === 'build')) {
    assertStagingOrigin(env.VITE_STAGING_AIRE_FRONTEND_ORIGIN, 'VITE_STAGING_AIRE_FRONTEND_ORIGIN')
    for (const key of ['VITE_STAGING_SNAPSHOT_AT', 'VITE_STAGING_CODE_SHA', 'VITE_API_URL', 'VITE_CLERK_PUBLISHABLE_KEY']) {
      if (!env[key]) throw new Error(`Staging build requires ${key}`)
    }
    const api = new URL(env.VITE_API_URL)
    if (api.protocol !== 'https:' || api.port || api.username || api.password || !/(?:^|[.-])staging(?:[.-]|$)/.test(api.hostname)) {
      throw new Error('Staging build requires an explicit HTTPS staging API hostname')
    }
    if (!/^[0-9a-f]{40}$/.test(env.VITE_STAGING_CODE_SHA)) throw new Error('VITE_STAGING_CODE_SHA must be a full commit SHA')
    if (Number.isNaN(Date.parse(env.VITE_STAGING_SNAPSHOT_AT))) throw new Error('VITE_STAGING_SNAPSHOT_AT must be a recorded timestamp')
    if (!env.VITE_CLERK_PUBLISHABLE_KEY.startsWith('pk_test_')) throw new Error('Staging build requires a separate test Clerk instance')
    if (env.VITE_AUTH_ENABLED === 'false') throw new Error('Staging build requires authentication')
  }
  const devApiOrigin = (() => {
    try {
      return new URL(env.VITE_API_URL || 'http://localhost:3000/api/v1').origin
    } catch {
      return 'http://localhost:3000'
    }
  })()

  const sentryAuthToken = env.SENTRY_AUTH_TOKEN?.trim()
  const uploadSentrySourceMaps = command === 'build' && Boolean(sentryAuthToken)

  return {
    // Tells the stale-chunk reload guard (src/lib/stale-chunk-reload.ts) one build from the next.
    define: { __APP_BUILD_ID__: JSON.stringify(new Date().toISOString()) },
    ...(uploadSentrySourceMaps ? { build: { sourcemap: 'hidden' as const } } : {}),
    test: {
      testTimeout: ORDINARY_TEST_TIMEOUT_MS,
      setupFiles: ['./src/test-support/setup.ts'],
      maxWorkers: localTestWorkers(process.env),
    },
    // A separate dependency cache lets the employee dev server run beside the staff one.
    ...(surface === 'employee' ? {
      cacheDir: 'node_modules/.vite-employee',
      server: {
        proxy: {
          '/manifest': {
            target: devApiOrigin,
            changeOrigin: true,
            rewrite: (reqPath: string) => reqPath.replace(/^\/manifest\//, '/api/v1/public/tenant_branding/manifest/'),
          },
        },
      },
    } : {
      server: {
        proxy: {
          '^/api/v1/(?:(?:admin|client)/employees/[0-9]+/w4_assisted_sessions|assisted_w4/sessions/(?:redeem|abort|cancel))(?:$|\\?)': {
            target: devApiOrigin,
            changeOrigin: true,
          },
        },
      },
    }),
    plugins: [
      surface === 'employee' && {
        name: 'employee-entry',
        transformIndexHtml: {
          order: 'pre',
          handler: () => employeeIndexHtml(),
        },
      },
      stagingBrowserContainment(env.VITE_DEPLOYMENT_ENV === 'staging'),
      react(),
      tailwindcss(),
      uploadSentrySourceMaps && sentryVitePlugin({
        authToken: sentryAuthToken,
        org: env.SENTRY_ORG?.trim(),
        project: env.SENTRY_PROJECT?.trim(),
        release: env.COMMIT_REF?.trim() ? { name: env.COMMIT_REF.trim() } : undefined,
        sourcemaps: {
          delete: true,
        },
        telemetry: false,
      }),
    ],
    resolve: {
      alias: [
        { find: '@', replacement: path.resolve(__dirname, './src') },
        // Select the entry before Rollup traverses the staff import graph.
        ...(surface === 'employee' ? [{
          find: /^\.\/App(?:\.tsx)?$/,
          replacement: path.resolve(__dirname, './src/EmployeeApp.tsx'),
        }] : []),
      ],
    },
  }
})
