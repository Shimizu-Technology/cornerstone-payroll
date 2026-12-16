#!/usr/bin/env node
// Runs after `vite build` (npm "postbuild") to write each surface's headers and
// redirects. The employee build also removes staff-only static files.
import { cpSync, existsSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import path from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { loadEnv } from 'vite'
import { config as assistedW4ProxyConfig } from '../netlify/edge-functions/assisted-w4-proxy-ip.js'

const webDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
const STAFF_ONLY_FILES = ['sw.js', 'offline.html', 'sitemap.xml', 'manifest.json', 'favicon.svg', 'icon-192.png', 'icon-512.png', 'og-image.png']
const ROBOTS_TXT = '# Employee app: nothing here is for search engines.\nUser-agent: *\nDisallow: /\n'
const DEFAULT_STAFF_API_ORIGIN = 'https://cornerstone-payroll-usw.onrender.com'
const DEFAULT_STAFF_CLERK_ORIGIN = 'https://clerk.shimizu-technology.com'

export function apiOrigin(apiUrl) {
  let url
  try {
    url = new URL(String(apiUrl ?? ''))
  } catch {
    throw new Error('VITE_API_URL must be an absolute https URL for the employee build')
  }
  if (url.protocol !== 'https:' || url.username || url.password) {
    throw new Error('VITE_API_URL must be an absolute https URL for the employee build')
  }
  return url.origin
}

export function staffApiOrigins(apiUrl) {
  const raw = String(apiUrl ?? '').trim()
  if (!raw || raw.startsWith('/')) {
    return {
      httpOrigin: DEFAULT_STAFF_API_ORIGIN,
      wsOrigin: DEFAULT_STAFF_API_ORIGIN.replace(/^https:/, 'wss:'),
    }
  }
  let url
  try {
    url = new URL(raw)
  } catch {
    throw new Error('VITE_API_URL must be a valid http(s) URL or relative path for the staff build')
  }
  if ((url.protocol !== 'https:' && url.protocol !== 'http:') || url.username || url.password) {
    throw new Error('VITE_API_URL must be a valid http(s) URL without credentials for the staff build')
  }
  const wsProtocol = url.protocol === 'https:' ? 'wss:' : 'ws:'
  return {
    httpOrigin: url.origin,
    wsOrigin: `${wsProtocol}//${url.host}`,
  }
}

const DEFAULT_POSTHOG_HOST = 'https://us.i.posthog.com'
const POSTHOG_US_HOSTS = new Set(['app.posthog.com', 'us.posthog.com', 'us.i.posthog.com', 'us-assets.i.posthog.com'])
const POSTHOG_EU_HOSTS = new Set(['eu.posthog.com', 'eu.i.posthog.com', 'eu-assets.i.posthog.com'])

export function posthogOrigins(env = {}) {
  if (env.VITE_DEPLOYMENT_ENV === 'staging' || env.VITE_DEPLOYMENT_ENV === 'local') return null
  if (env.VITE_PUBLIC_POSTHOG_ENABLED !== 'true') return null
  const key = String(env.VITE_PUBLIC_POSTHOG_KEY ?? '').trim()
  if (!key || key === 'YOUR_POSTHOG_KEY') return null

  const rawHost = String(env.VITE_PUBLIC_POSTHOG_HOST ?? '').trim() || DEFAULT_POSTHOG_HOST
  let url
  try {
    url = new URL(rawHost)
  } catch {
    throw new Error('VITE_PUBLIC_POSTHOG_HOST must be an absolute https URL when PostHog is enabled')
  }
  if (url.protocol !== 'https:' || url.username || url.password || url.port) {
    throw new Error('VITE_PUBLIC_POSTHOG_HOST must be an official PostHog HTTPS host when PostHog is enabled')
  }

  const hostname = url.hostname.toLowerCase()
  if (POSTHOG_US_HOSTS.has(hostname)) {
    return {
      apiOrigin: DEFAULT_POSTHOG_HOST,
      assetsOrigin: 'https://us-assets.i.posthog.com',
    }
  }
  if (POSTHOG_EU_HOSTS.has(hostname)) {
    return {
      apiOrigin: 'https://eu.i.posthog.com',
      assetsOrigin: 'https://eu-assets.i.posthog.com',
    }
  }
  throw new Error(
    'VITE_PUBLIC_POSTHOG_HOST must be an official PostHog US or EU host (e.g. https://us.i.posthog.com or https://eu.i.posthog.com)',
  )
}

const SENTRY_INGEST_HOST_PATTERN = /^(?:(?:[a-z0-9-]+\.)?ingest(?:\.[a-z0-9-]+)?\.sentry\.io|sentry\.io)$/i

export function sentryOrigin(env = {}) {
  if (env.VITE_DEPLOYMENT_ENV === 'local') return null
  const rawDsn = String(env.VITE_SENTRY_DSN ?? '').trim()
  if (!rawDsn) return null

  let url
  try {
    url = new URL(rawDsn)
  } catch {
    throw new Error('VITE_SENTRY_DSN must be a valid Sentry HTTPS DSN URL')
  }
  if (url.protocol !== 'https:' || url.port || !SENTRY_INGEST_HOST_PATTERN.test(url.hostname)) {
    throw new Error('VITE_SENTRY_DSN must use an official Sentry HTTPS ingest host')
  }
  return `https://${url.hostname.toLowerCase()}`
}

// Same host rule as ClerkTokenVerifier::HOSTNAME_PATTERN (api/app/services/clerk_token_verifier.rb),
// so the build accepts exactly the frontend API hosts the API would verify tokens for.
const CLERK_HOSTNAME = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$/i

// A Clerk publishable key is `pk_<env>_` plus base64 of "<frontend API host>$".
// A production build refuses a `pk_test_` (development instance) key.
export function clerkFrontendOrigin(publishableKey, { production = false } = {}) {
  const match = /^pk_(test|live)_([A-Za-z0-9+/=_-]+)$/.exec(String(publishableKey ?? ''))
  const decoded = match && Buffer.from(match[2], 'base64').toString('utf8')
  const host = decoded?.endsWith('$') ? decoded.slice(0, -1) : ''
  if (!match || !CLERK_HOSTNAME.test(host)) {
    throw new Error('VITE_CLERK_PUBLISHABLE_KEY must be a Clerk publishable key for the employee build')
  }
  if (production && match[1] !== 'live') {
    throw new Error('VITE_CLERK_PUBLISHABLE_KEY must be a pk_live_ key when VITE_DEPLOYMENT_ENV=production')
  }
  return `https://${host.toLowerCase()}`
}

// Sources follow Clerk's CSP guide for a self-hosted frontend (production instance, own
// Clerk frontend API domain): https://clerk.com/docs/guides/secure/best-practices/csp-headers
//   script-src  frontend API host, https://challenges.cloudflare.com, https://*.protect.clerk.com
//   connect-src frontend API host, https://*.protect.clerk.com:*  (":*" is required: those hosts use ports other than 443)
//   frame-src   https://challenges.cloudflare.com, https://*.protect.clerk.com
//   img-src     https://img.clerk.com
//   worker-src  'self' blob:      style-src 'self' 'unsafe-inline'      form-action 'self'
// Beyond that guide: the employee API, Clerk telemetry, Google Fonts, tenant logo hosts, and
// (only when PostHog is enabled in the build) the exact official PostHog ingestion and assets
// origins (e.g. https://us.i.posthog.com and https://us-assets.i.posthog.com). Custom hosts
// are rejected so script-src is never opened to arbitrary third-party domains.
// The only wildcards allowed are the documented Clerk ones (employeeSurfaceDeploy.test.ts enforces that).
export function contentSecurityPolicy({ apiOrigin: api, clerkOrigin, posthog = null, sentry = null }) {
  const posthogScriptSources = posthog ? [posthog.assetsOrigin] : []
  const posthogConnectSources = posthog
    ? Array.from(new Set([posthog.apiOrigin, posthog.assetsOrigin]))
    : []
  const sentryConnectSources = sentry ? [sentry] : []
  const scriptSrc = [
    "'self'",
    clerkOrigin,
    'https://challenges.cloudflare.com',
    'https://*.protect.clerk.com',
    ...posthogScriptSources,
  ].join(' ')
  const connectSrc = [
    "'self'",
    api,
    clerkOrigin,
    'https://*.protect.clerk.com:*',
    'https://clerk-telemetry.com',
    'https://*.clerk-telemetry.com',
    ...posthogConnectSources,
    ...sentryConnectSources,
  ].join(' ')

  return [
    "default-src 'self'",
    "manifest-src 'self' blob:",
    `script-src ${scriptSrc}`,
    // Clerk's components and the Google Fonts stylesheet in index.html inject styles.
    "style-src 'self' 'unsafe-inline' https://fonts.googleapis.com",
    "font-src 'self' https://fonts.gstatic.com data:",
    // https://img.clerk.com is Clerk's avatar host. Tenant logos come from a public HTTPS asset host
    // that differs per client, so any HTTPS image source stays allowed.
    "img-src 'self' data: blob: https://img.clerk.com https:",
    `connect-src ${connectSrc}`,
    "frame-src 'self' blob: https://challenges.cloudflare.com https://*.protect.clerk.com",
    "worker-src 'self' blob:",
    "object-src 'none'",
    "base-uri 'self'",
    "form-action 'self'",
    "frame-ancestors 'none'",
    'upgrade-insecure-requests',
  ].join('; ')
}

export function renderHeaders(template, origins) {
  const csp = contentSecurityPolicy(origins)
  const rendered = template.replaceAll('{{CSP}}', csp)
  if (/\{\{[A-Z_]+\}\}/.test(rendered)) throw new Error('Unfilled placeholder in employee _headers template')
  return rendered
}

export function renderRedirects(template, origins) {
  const rendered = template.replaceAll('{{API_ORIGIN}}', origins.apiOrigin)
  if (/\{\{[A-Z_]+\}\}/.test(rendered)) throw new Error('Unfilled placeholder in employee _redirects template')
  return rendered
}

export function finalizeEmployeeDist({ distDir, deployDir, env }) {
  if (!existsSync(path.join(distDir, 'index.html'))) throw new Error(`No build output in ${distDir}`)
  const origins = {
    apiOrigin: apiOrigin(env.VITE_API_URL),
    clerkOrigin: clerkFrontendOrigin(env.VITE_CLERK_PUBLISHABLE_KEY, {
      production: env.VITE_DEPLOYMENT_ENV === 'production',
    }),
    posthog: posthogOrigins(env),
    sentry: sentryOrigin(env),
  }
  writeFileSync(
    path.join(distDir, '_headers'),
    renderHeaders(readFileSync(path.join(deployDir, '_headers.template'), 'utf8'), origins),
  )
  cpSync(path.join(deployDir, 'legal'), path.join(distDir, 'legal'), { recursive: true })
  writeFileSync(
    path.join(distDir, '_redirects'),
    renderRedirects(readFileSync(path.join(deployDir, '_redirects'), 'utf8'), origins),
  )
  writeFileSync(path.join(distDir, 'robots.txt'), ROBOTS_TXT)
  for (const file of STAFF_ONLY_FILES) rmSync(path.join(distDir, file), { force: true })
  return origins
}

export function staffReportOnlyCsp({ apiOrigin: api, apiWsOrigin, clerkOrigin, posthog = null, sentry = null }) {
  const posthogScriptSources = posthog ? [posthog.assetsOrigin] : []
  const posthogConnectSources = posthog
    ? Array.from(new Set([posthog.apiOrigin, posthog.assetsOrigin]))
    : []
  const sentryConnectSources = sentry ? [sentry] : []
  const scriptSrc = [
    "'self'",
    clerkOrigin,
    'https://challenges.cloudflare.com',
    'https://*.protect.clerk.com',
    ...posthogScriptSources,
  ].join(' ')
  const connectSrc = [
    "'self'",
    api,
    apiWsOrigin,
    clerkOrigin,
    'https://*.protect.clerk.com:*',
    'https://clerk-telemetry.com',
    'https://*.clerk-telemetry.com',
    'https://*.r2.cloudflarestorage.com',
    'https://tile.openstreetmap.org',
    ...posthogConnectSources,
    ...sentryConnectSources,
  ].join(' ')

  return [
    "default-src 'self'",
    `script-src ${scriptSrc}`,
    "style-src 'self' 'unsafe-inline' https://fonts.googleapis.com",
    "font-src 'self' https://fonts.gstatic.com data:",
    // Allow configurable external HTTPS tenant logo URLs shown in staff Employee App Settings.
    `img-src 'self' data: blob: https://img.clerk.com https://*.r2.cloudflarestorage.com ${api} https:`,
    `connect-src ${connectSrc}`,
    "frame-src 'self' blob: https://challenges.cloudflare.com https://*.protect.clerk.com",
    "worker-src 'self' blob:",
    "object-src 'none'",
    "base-uri 'self'",
    "form-action 'self'",
    "frame-ancestors 'none'",
  ].join('; ')
}

// Vite names every file in /assets/ after a hash of its contents, so a given
// URL never changes. Without a rule Netlify serves them with max-age=0, and each
// visit spends a round trip per file asking whether it changed. Netlify applies
// _headers by request path, even to a 404, so a "/assets/*" rule would also
// cache the 404 for a missing old chunk for a year. Each built file therefore
// gets its own exact rule: a path that doesn't exist matches none and keeps
// Netlify's revalidating default. Only names carrying a Vite content hash
// qualify. The staff "/*" block sets no Cache-Control, so Netlify's rule
// merging leaves these alone.
export const STAFF_ASSET_CACHE_CONTROL = 'public, max-age=31536000, immutable'
const HASHED_ASSET = /-[A-Za-z0-9_-]{8}\.[A-Za-z0-9]+$/

// A file copied from public/assets/ keeps its own name, which can look hashed
// (inter-semibold.woff2) without being immutable, so those never qualify.
export function hashedStaffAssets(distDir, publicAssetsDir = path.join(webDir, 'public', 'assets')) {
  const assetsDir = path.join(distDir, 'assets')
  if (!existsSync(assetsDir)) return []
  const copied = new Set(existsSync(publicAssetsDir) ? readdirSync(publicAssetsDir) : [])
  return readdirSync(assetsDir, { withFileTypes: true })
    .filter((entry) => entry.isFile() && !copied.has(entry.name) && HASHED_ASSET.test(entry.name))
    .map((entry) => entry.name)
    .sort()
}

function staffAssetCacheRules(assetFiles) {
  return assetFiles.flatMap((name) => ['', `/assets/${name}`, `  Cache-Control: ${STAFF_ASSET_CACHE_CONTROL}`])
}

export function renderStaffHeaders(origins, assetFiles = []) {
  const cspReportOnly = staffReportOnlyCsp(origins)
  return [
    '# Staff surface headers generated by scripts/finalize-surface-dist.mjs from build configuration.',
    '/*',
    "  Content-Security-Policy: frame-ancestors 'none'",
    `  Content-Security-Policy-Report-Only: ${cspReportOnly}`,
    '  X-Frame-Options: DENY',
    '  X-Content-Type-Options: nosniff',
    '  Referrer-Policy: no-referrer',
    '  Permissions-Policy: camera=(), microphone=(), geolocation=(self), payment=(), usb=()',
    '  Cross-Origin-Opener-Policy: same-origin-allow-popups',
    ...staffAssetCacheRules(assetFiles),
    '',
  ].join('\n')
}

export function finalizeStaffDist({ distDir, env }) {
  if (!existsSync(path.join(distDir, 'index.html'))) throw new Error(`No build output in ${distDir}`)
  const { httpOrigin, wsOrigin } = staffApiOrigins(env.VITE_API_URL)
  const clerkOrigin = String(env.VITE_CLERK_PUBLISHABLE_KEY ?? '').trim()
    ? clerkFrontendOrigin(env.VITE_CLERK_PUBLISHABLE_KEY, {
      production: env.VITE_DEPLOYMENT_ENV === 'production',
    })
    : DEFAULT_STAFF_CLERK_ORIGIN
  const posthog = posthogOrigins(env) ?? (['staging', 'local'].includes(env.VITE_DEPLOYMENT_ENV)
    ? null
    : { apiOrigin: DEFAULT_POSTHOG_HOST, assetsOrigin: 'https://us-assets.i.posthog.com' })
  const sentry = sentryOrigin(env)
  const origins = { apiOrigin: httpOrigin, apiWsOrigin: wsOrigin, clerkOrigin, posthog, sentry }
  writeFileSync(path.join(distDir, '_headers'), renderStaffHeaders(origins, hashedStaffAssets(distDir)))
  const staffRedirects = readFileSync(path.join(webDir, 'public', '_redirects'), 'utf8')
  const apiUrl = String(env.VITE_API_URL ?? '').trim()
  // Use the configured API only. The default CSP allowlist is not a routing target.
  const handoffProxies = apiUrl && !apiUrl.startsWith('/')
    ? assistedW4ProxyConfig.path.map((route) => `${route}  ${httpOrigin}${route}  200`).join('\n') + '\n\n'
    : ''
  writeFileSync(path.join(distDir, '_redirects'), staffRedirects.replace('# SPA fallback', `${handoffProxies}# SPA fallback`))
  return origins
}

export function main(env = { ...loadEnv('production', webDir, ''), ...process.env }, { distDir = path.join(webDir, 'dist') } = {}) {
  const surface = env.VITE_APP_SURFACE ?? 'staff'
  if (surface !== 'employee') {
    const origins = finalizeStaffDist({ distDir, env })
    console.log(`Staff deploy files written (API ${origins.apiOrigin}, Clerk ${origins.clerkOrigin}).`)
    return
  }
  const origins = finalizeEmployeeDist({
    distDir,
    deployDir: path.join(webDir, 'deploy', 'employee'),
    env,
  })
  console.log(`Employee deploy files written (API ${origins.apiOrigin}, Clerk ${origins.clerkOrigin}).`)
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) main()
