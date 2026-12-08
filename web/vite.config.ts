import { assertDeploymentFlags, assertLocalBuild, assertStagingOrigin, stagingBrowserContainment } from './build/staging'
import { employeeIndexHtml } from './build/employee-html'
import { defineConfig, loadEnv, type UserConfig } from 'vite'
import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'
import { sentryVitePlugin } from '@sentry/vite-plugin'
import path from 'path'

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
    ...(uploadSentrySourceMaps ? { build: { sourcemap: 'hidden' as const } } : {}),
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
