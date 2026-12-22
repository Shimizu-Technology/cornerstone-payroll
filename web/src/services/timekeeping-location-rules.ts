import api from '@/services/api';

// Site location rules for phone punches (p3.03, #876).

export type LocationEnforcement = 'off' | 'flag' | 'require';
export type LocationUnavailableAction = 'block' | 'flag';

export interface SitePin {
  latitude: number;
  longitude: number;
  radius_meters: number;
  label: string | null;
  set_at: string;
  set_by_name: string;
}

export interface LocationRulesSite {
  id: number;
  name: string;
  code: string | null;
  status: 'active' | 'archived';
  pin: SitePin | null;
}

export interface LocationPolicy {
  enforcement: LocationEnforcement;
  unavailable_action: LocationUnavailableAction;
  /** How far the phone's reported GPS accuracy may widen a site's radius (0 to 250 m, 100 by default). */
  accuracy_allowance_meters?: number;
  description: string;
  updated_at: string | null;
  updated_by_name: string | null;
}

export interface LocationRules {
  company_id: number;
  can_manage: boolean;
  place_search_provider: 'nominatim' | 'google' | null;
  place_search_available: boolean;
  radius_bounds: { min_meters: number; max_meters: number };
  accuracy_allowance_bounds?: { min_meters: number; max_meters: number; default_meters: number };
  policy: LocationPolicy;
  worker_notice: string;
  sites: LocationRulesSite[];
}

export interface PlaceResult {
  label: string;
  latitude: number;
  longitude: number;
}

export interface SitePinInput {
  latitude: string;
  longitude: string;
  radius_meters: number;
  label: string | null;
}

const createTimekeepingLocationRulesApi = (base: '/admin' | '/client') => ({
  get: () => api.get<LocationRules>(`${base}/timekeeping_location_rules`),
  getForSupervisor: () => api.get<LocationRules>('/supervisor/location_rules'),
  updatePolicy: (policy: { enforcement: LocationEnforcement; unavailable_action: LocationUnavailableAction; accuracy_allowance_meters?: number }) =>
    api.put<{ policy: LocationPolicy }>(`${base}/timekeeping_location_rules/policy`, policy),
  updatePin: (siteId: number, pin: SitePinInput) =>
    api.put<{ site: LocationRulesSite }>(`${base}/timekeeping_location_rules/sites/${siteId}/pin`, pin),
  clearPin: (siteId: number) =>
    api.delete<{ site: LocationRulesSite }>(`${base}/timekeeping_location_rules/sites/${siteId}/pin`),
  searchPlaces: (query: string) =>
    api.get<{ results: PlaceResult[] }>(`${base}/timekeeping_location_rules/place_search?q=${encodeURIComponent(query)}`),
});

export const timekeepingLocationRulesApi = createTimekeepingLocationRulesApi('/admin');
export const clientTimekeepingLocationRulesApi = createTimekeepingLocationRulesApi('/client');

export const FEET_PER_METER = 3.28084;

/** Validates a pin draft the way the API does; returns a message per invalid field. */
export function validatePinDraft(
  draft: { latitude: string; longitude: string; radius: string; unit: 'm' | 'ft' },
  bounds: { min_meters: number; max_meters: number },
): { latitude?: string; longitude?: string; radius?: string; radiusMeters: number | null } {
  const errors: { latitude?: string; longitude?: string; radius?: string; radiusMeters: number | null } = { radiusMeters: null };
  const decimal = /^-?\d{1,3}(\.\d{1,12})?$/;
  const lat = Number(draft.latitude.trim());
  const lng = Number(draft.longitude.trim());
  if (!decimal.test(draft.latitude.trim()) || lat < -90 || lat > 90) errors.latitude = 'Enter a latitude from -90 to 90, like 13.4745.';
  if (!decimal.test(draft.longitude.trim()) || lng < -180 || lng > 180) errors.longitude = 'Enter a longitude from -180 to 180, like 144.7505.';

  const raw = draft.radius.trim();
  const value = Number(raw);
  if (!/^\d{1,5}(\.\d+)?$/.test(raw) || !Number.isFinite(value)) {
    errors.radius = 'Enter the allowed distance as a number.';
    return errors;
  }
  const meters = Math.round(draft.unit === 'ft' ? value / FEET_PER_METER : value);
  if (meters < bounds.min_meters || meters > bounds.max_meters) {
    const min = draft.unit === 'ft' ? `${Math.ceil(bounds.min_meters * FEET_PER_METER)} ft` : `${bounds.min_meters} m`;
    const max = draft.unit === 'ft' ? `${Math.floor(bounds.max_meters * FEET_PER_METER).toLocaleString()} ft` : `${bounds.max_meters.toLocaleString()} m`;
    errors.radius = `Use a distance from ${min} to ${max}.`;
  } else {
    errors.radiusMeters = meters;
  }
  return errors;
}

export const ENFORCEMENT_LABELS: Record<LocationPolicy['enforcement'], string> = {
  off: 'Off',
  flag: 'Flag for review',
  require: 'Require on site',
};

export function unavailableLabel(policy: LocationPolicy): string {
  return policy.unavailable_action === 'block'
    ? 'Refused or unavailable location: the clock-in is not saved; the worker records the time for review.'
    : 'Refused or unavailable location: the clock-in is saved and flagged for review.';
}

export function radiusText(meters: number): string {
  return `${meters.toLocaleString()} m (${Math.round(meters * FEET_PER_METER).toLocaleString()} ft)`;
}

/** OpenStreetMap at the pin, for checking it lands on the right building. */
export function mapLink(pin: Pick<SitePin, 'latitude' | 'longitude'>): string {
  return `https://www.openstreetmap.org/?mlat=${pin.latitude}&mlon=${pin.longitude}#map=18/${pin.latitude}/${pin.longitude}`;
}
