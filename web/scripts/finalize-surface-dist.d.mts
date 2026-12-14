export interface PostHogOrigins {
  apiOrigin: string
  assetsOrigin: string
}

export interface StaffApiOrigins {
  httpOrigin: string
  wsOrigin: string
}

export function apiOrigin(apiUrl: unknown): string
export function staffApiOrigins(apiUrl: unknown): StaffApiOrigins
export function clerkFrontendOrigin(publishableKey: unknown, options?: { production?: boolean }): string
export function posthogOrigins(env?: Record<string, string | undefined>): PostHogOrigins | null
export function sentryOrigin(env?: Record<string, string | undefined>): string | null
export function contentSecurityPolicy(origins: {
  apiOrigin: string
  clerkOrigin: string
  posthog?: PostHogOrigins | null
  sentry?: string | null
}): string
export function staffReportOnlyCsp(origins: {
  apiOrigin: string
  apiWsOrigin: string
  clerkOrigin: string
  posthog?: PostHogOrigins | null
  sentry?: string | null
}): string
export function renderHeaders(
  template: string,
  origins: { apiOrigin: string; clerkOrigin: string; posthog?: PostHogOrigins | null; sentry?: string | null },
): string
export const STAFF_ASSET_CACHE_CONTROL: string
export function hashedStaffAssets(distDir: string, publicAssetsDir?: string): string[]
export function renderStaffHeaders(
  origins: {
    apiOrigin: string
    apiWsOrigin: string
    clerkOrigin: string
    posthog?: PostHogOrigins | null
    sentry?: string | null
  },
  assetFiles?: string[],
): string
export function finalizeEmployeeDist(options: {
  distDir: string
  deployDir: string
  env: Record<string, string | undefined>
}): { apiOrigin: string; clerkOrigin: string; posthog: PostHogOrigins | null; sentry: string | null }
export function finalizeStaffDist(options: {
  distDir: string
  env: Record<string, string | undefined>
}): { apiOrigin: string; apiWsOrigin: string; clerkOrigin: string; posthog: PostHogOrigins | null; sentry: string | null }
export function main(env?: Record<string, string | undefined>, options?: { distDir?: string }): void
