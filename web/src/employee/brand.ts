// Tenant branding for the employee app. GET /api/v1/public/tenant_branding
// returns { name, app_name, logo_url, primary_color, accent_color, main_phone }
// for an enabled client subdomain, or 404 (TenantSubdomainRegistry.branding_for).
//
// A client's colors become roles, never raw paint:
// - action: buttons, links and the active tab. Always passes 4.5:1 under white text.
// - decoration: the client's own color, for non-text accents only.
// - indicator: tab underlines and selection bars. The client's color when it stands
//   out from white (3:1), otherwise the action color.
// - accent: chips and highlights, always paired with accentInk (usually dark text).
// A light client color, such as a yellow, never carries white text: it becomes the
// accent with dark text, and buttons use a neutral dark shade instead.

export interface TenantBrandIconsPayload {
  apple_touch_180: string;
  icon_192: string;
  icon_512: string;
  maskable_512: string;
  favicon_32: string;
  favicon_48: string;
}

export interface TenantBrandIcons {
  appleTouch180: string;
  icon192: string;
  icon512: string;
  maskable512: string;
  favicon32: string;
  favicon48: string;
}

export interface TenantBranding {
  name: string;
  app_name?: string | null;
  logo_url: string | null;
  icons?: TenantBrandIconsPayload | null;
  primary_color: string | null;
  accent_color: string | null;
  /** The company's main phone, unless the client turned it off. Public, so it can show before sign-in. */
  main_phone?: string | null;
  /** True only for a demo company (D-3); real companies never show the Demo pill. */
  demo?: boolean;
  /** The employer lets employees sign up with a phone number instead of an email. */
  phone_sign_in?: boolean;
}

export interface EmployeeBrand {
  name: string;
  /** The client's own name for the app ("MoSa's Team"), if set. */
  appName: string | null;
  logoUrl: string | null;
  /** Server-generated PNG icon variants when an uploaded logo is stored. */
  icons: TenantBrandIcons | null;
  monogram: string;
  /** The company's main phone, for "Can't sign in?" and Help. Never a named person before sign-in. */
  mainPhone: string | null;
  /** True when no client branding was found; copy then avoids naming an employer. */
  isFallback: boolean;
  /**
   * True at the shared address (no client branding), and it stays true once the
   * person's employer is known there: the app can't tell how they sign in.
   */
  sharedAddress?: boolean;
  /** True only when this employer is a demo company (D-3). */
  demo: boolean;
  /** Sign-up and sign-in offer a phone number (the API still decides). */
  phoneSignIn?: boolean;
  action: string;
  /** True when the action color isn't the client's color as entered. */
  actionAdjusted: boolean;
  /** A light tint of the action color, for icon backgrounds. */
  actionTint: string;
  decoration: string;
  indicator: string;
  accent: string;
  accentInk: string;
}

export const FALLBACK_BRAND_NAME = 'Cornerstone Payroll';
// Payroll blue (primary-700 in index.css).
export const FALLBACK_BRAND_COLOR = '#194baa';
// Slate-800, for buttons when the client's color is too light to carry white text.
export const NEUTRAL_ACTION_COLOR = '#1e293b';
export const INK = '#0f172a';
const WHITE = '#ffffff';
// Warning-100 from index.css: the chip color when a client has no usable accent.
const DEFAULT_ACCENT = '#fef3c7';

export const MIN_TEXT_CONTRAST = 4.5;
export const MIN_INDICATOR_CONTRAST = 3;
// Colors lighter than this are "light": darkening them enough for white text
// turns them muddy, so they stay as accents with dark text.
const LIGHT_LUMINANCE = 0.4;

const HEX_COLOR = /^#[0-9a-f]{6}$/i;

type Rgb = [number, number, number];

function hexToRgb(hex: string): Rgb {
  const n = parseInt(hex.slice(1), 16);
  return [(n >> 16) & 255, (n >> 8) & 255, n & 255];
}

function rgbToHex(rgb: Rgb): string {
  return `#${rgb.map((v) => Math.round(Math.min(255, Math.max(0, v))).toString(16).padStart(2, '0')).join('')}`;
}

function relativeLuminance(hex: string): number {
  const channel = (v: number) => {
    const s = v / 255;
    return s <= 0.03928 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4;
  };
  const [r, g, b] = hexToRgb(hex);
  return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b);
}

export function contrastRatio(a: string, b: string): number {
  const [light, dark] = [relativeLuminance(a), relativeLuminance(b)].sort((x, y) => y - x);
  return (light + 0.05) / (dark + 0.05);
}

export function contrastWithWhite(hex: string): number {
  return contrastRatio(hex, WHITE);
}

/** Darken a color until white text on it passes 4.5:1, for reading in sunlight. */
export function readableBrandColor(hex: string): { color: string; adjusted: boolean } {
  let rgb = hexToRgb(hex);
  let steps = 0;
  while (contrastWithWhite(rgbToHex(rgb)) < MIN_TEXT_CONTRAST && steps < 60) {
    rgb = rgb.map((v) => v * 0.93) as Rgb;
    steps += 1;
  }
  return { color: rgbToHex(rgb), adjusted: steps > 0 };
}

export function isLightColor(hex: string): boolean {
  return relativeLuminance(hex) > LIGHT_LUMINANCE;
}

/** The button color for a client color: as entered, a darker shade, or neutral for light colors. */
export function actionColorFor(hex: string): { color: string; adjusted: boolean } {
  if (contrastWithWhite(hex) >= MIN_TEXT_CONTRAST) return { color: hex, adjusted: false };
  if (isLightColor(hex)) return { color: NEUTRAL_ACTION_COLOR, adjusted: true };
  return readableBrandColor(hex);
}

export function tintOf(hex: string, amount = 0.9): string {
  return rgbToHex(hexToRgb(hex).map((v) => v + (255 - v) * amount) as Rgb);
}

/** A chip color and the text that goes on it. Dark text unless only white passes. */
export function accentPair(hex: string): { accent: string; ink: string } {
  if (contrastRatio(hex, INK) >= MIN_TEXT_CONTRAST) return { accent: hex, ink: INK };
  if (contrastWithWhite(hex) >= MIN_TEXT_CONTRAST) return { accent: hex, ink: WHITE };
  // A mid-tone that suits neither: lighten it until dark text passes.
  let color = hex;
  for (let amount = 0.1; contrastRatio(color, INK) < MIN_TEXT_CONTRAST && amount <= 1; amount += 0.1) {
    color = tintOf(hex, amount);
  }
  return { accent: color, ink: INK };
}

function monogramOf(name: string): string {
  const letter = name.match(/[\p{L}\p{N}]/u)?.[0];
  return letter ? letter.toUpperCase() : 'C';
}

function httpsUrl(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  try {
    return new URL(value).protocol === 'https:' ? value : null;
  } catch {
    return null;
  }
}

function dialable(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  const digits = value.replace(/\D/g, '');
  return /^\+?[\d\s().-]+$/.test(value.trim()) && digits.length >= 7 && digits.length <= 15 ? value.trim() : null;
}

function hexOrNull(value: unknown): string | null {
  return typeof value === 'string' && HEX_COLOR.test(value) ? value.toLowerCase() : null;
}

function parseIcons(value: unknown): TenantBrandIcons | null {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return null;
  const raw = value as Record<string, unknown>;
  const appleTouch180 = httpsUrl(raw.apple_touch_180);
  const icon192 = httpsUrl(raw.icon_192);
  const icon512 = httpsUrl(raw.icon_512);
  const maskable512 = httpsUrl(raw.maskable_512);
  const favicon32 = httpsUrl(raw.favicon_32);
  const favicon48 = httpsUrl(raw.favicon_48);
  if (!appleTouch180 || !icon192 || !icon512 || !maskable512 || !favicon32 || !favicon48) return null;
  return { appleTouch180, icon192, icon512, maskable512, favicon32, favicon48 };
}

export function brandFrom(branding: TenantBranding | null): EmployeeBrand {
  const tenantName = typeof branding?.name === 'string' ? branding.name.trim() : '';
  // Without a name there's no employer to show, so the whole brand falls back.
  if (!tenantName) branding = null;
  const name = tenantName || FALLBACK_BRAND_NAME;
  const primary = hexOrNull(branding?.primary_color) ?? FALLBACK_BRAND_COLOR;
  const { color: action, adjusted } = actionColorFor(primary);
  const accentSource = hexOrNull(branding?.accent_color) ?? (isLightColor(primary) ? primary : DEFAULT_ACCENT);
  const { accent, ink } = accentPair(accentSource);
  return {
    name,
    appName: branding && typeof branding.app_name === 'string' && branding.app_name.trim() ? branding.app_name.trim() : null,
    logoUrl: branding ? httpsUrl(branding.logo_url) : null,
    icons: branding ? parseIcons(branding.icons) : null,
    monogram: monogramOf(name),
    mainPhone: branding ? dialable(branding.main_phone) : null,
    isFallback: !branding,
    sharedAddress: !branding,
    demo: branding?.demo === true,
    phoneSignIn: branding?.phone_sign_in === true,
    action,
    actionAdjusted: adjusted,
    actionTint: tintOf(action),
    decoration: primary,
    indicator: contrastWithWhite(primary) >= MIN_INDICATOR_CONTRAST ? primary : action,
    accent,
    accentInk: ink,
  };
}

/**
 * On the shared host there's no client branding, but once the person picks an
 * employer (or has only one) its name is known: the header and copy then name
 * it ("Ask your manager at Coral Kitchen"). Colors, logo and main phone stay
 * neutral, since only a client subdomain's branding sets those.
 */
export function employerBrand(brand: EmployeeBrand, companyName: string | null | undefined, demo = false): EmployeeBrand {
  const isDemo = brand.demo || demo === true;
  const name = companyName?.trim();
  if (!brand.isFallback || !name) return isDemo === brand.demo ? brand : { ...brand, demo: isDemo };
  return { ...brand, name, monogram: monogramOf(name), isFallback: false, demo: isDemo };
}

/** CSS custom properties for the brand roles. */
export function brandStyle(brand: EmployeeBrand): Record<string, string> {
  return {
    '--action': brand.action,
    '--action-tint': brand.actionTint,
    '--brand': brand.decoration,
    '--indicator': brand.indicator,
    '--accent': brand.accent,
    '--accent-ink': brand.accentInk,
  };
}

function stringOrNull(value: unknown): boolean {
  return value === null || value === undefined || typeof value === 'string';
}

function isIconsOrNull(value: unknown): boolean {
  if (value === null || value === undefined) return true;
  if (typeof value !== 'object' || Array.isArray(value)) return false;
  const raw = value as Record<string, unknown>;
  return ['apple_touch_180', 'icon_192', 'icon_512', 'maskable_512', 'favicon_32', 'favicon_48']
    .every((key) => typeof raw[key] === 'string');
}

function isTenantBranding(value: unknown): value is TenantBranding {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) return false;
  const branding = value as Record<string, unknown>;
  return (branding.subdomain_enabled === undefined || branding.subdomain_enabled === true)
    && typeof branding.name === 'string' && branding.name.trim() !== ''
    && stringOrNull(branding.logo_url) && isIconsOrNull(branding.icons)
    && stringOrNull(branding.primary_color) && stringOrNull(branding.accent_color)
    && stringOrNull(branding.app_name) && stringOrNull(branding.main_phone)
    && (branding.demo === undefined || typeof branding.demo === 'boolean')
    && (branding.phone_sign_in === undefined || typeof branding.phone_sign_in === 'boolean');
}

export type TenantBrandingResult =
  | { status: 'enabled'; branding: TenantBranding }
  | { status: 'disabled' }
  | { status: 'error' };

const BRANDING_TIMEOUT_MS = 6_000;

export async function fetchTenantBranding(
  host: string,
  { baseUrl, signal, fetchImpl = fetch }: { baseUrl: string; signal?: AbortSignal; fetchImpl?: typeof fetch },
): Promise<TenantBrandingResult> {
  const error = { status: 'error' } as const;
  if (globalThis.navigator?.onLine === false || signal?.aborted) return error;

  const controller = new AbortController();
  const abort = () => controller.abort();
  signal?.addEventListener('abort', abort, { once: true });
  const aborted = new Promise<typeof error>(resolve => {
    controller.signal.addEventListener('abort', () => resolve(error), { once: true });
  });
  const timer = setTimeout(abort, BRANDING_TIMEOUT_MS);

  try {
    const url = new URL(`${baseUrl}/public/tenant_branding`, globalThis.location?.origin ?? 'http://localhost');
    url.searchParams.set('host', host);
    const request = fetchImpl(url, {
      credentials: 'omit', cache: 'no-store', signal: controller.signal, headers: { Accept: 'application/json' },
    }).then(async (response): Promise<TenantBrandingResult> => {
      if (response.status === 404) return { status: 'disabled' };
      if (!response.ok) return error;
      const data: unknown = await response.json();
      if (data && typeof data === 'object' && 'subdomain_enabled' in data && data.subdomain_enabled === false) {
        return { status: 'disabled' };
      }
      return isTenantBranding(data) ? { status: 'enabled', branding: data } : error;
    });
    return await Promise.race([request, aborted]);
  } catch {
    return error;
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener('abort', abort);
  }
}

/**
 * "MoSa's" stays "MoSa's", "Pelican Row Bakery" becomes "Pelican Row Bakery's",
 * and "Two Brothers" becomes "Two Brothers'". Company names often already end in 's.
 */
export function possessive(name: string): string {
  const trimmed = name.trim();
  if (/['’]s$/i.test(trimmed)) return trimmed;
  if (/s$/i.test(trimmed)) return `${trimmed}'`;
  return `${trimmed}'s`;
}

/**
 * "Ask your manager at Harbor Finch Kitchen." Without client branding we don't know the employer's name.
 * A 1099 contractor has no manager there: "Ask Harbor Finch Kitchen.", or "Ask the company." unbranded.
 */
export function askManager(brand: EmployeeBrand, prefix = 'Ask your manager', contractor = false): string {
  if (contractor) return `${prefix.replace(/\byour manager\b/, () => (brand.isFallback ? 'the company' : brand.name))}.`;
  return brand.isFallback ? `${prefix}.` : `${prefix} at ${brand.name}.`;
}

/** The company by name, or "your employer" (a contractor: "the company") when the app has no branding. */
export function companyFor(brand: EmployeeBrand, contractor: boolean, capital = false): string {
  if (!brand.isFallback) return brand.name;
  const word = contractor ? 'the company' : 'your employer';
  return capital ? word[0].toUpperCase() + word.slice(1) : word;
}

/** The name of the app itself: the client's own ("MoSa's Team"), or "MoSa's employee app". */
export function appTitle(brand: EmployeeBrand): string {
  if (brand.appName) return brand.appName;
  return brand.isFallback ? FALLBACK_BRAND_NAME : `${possessive(brand.name)} employee app`;
}

/** The browser tab and Home Screen title: "Pay stubs · MoSa's employee app". */
export function pageTitle(title: string, brand: EmployeeBrand): string {
  return `${title} · ${appTitle(brand)}`;
}
