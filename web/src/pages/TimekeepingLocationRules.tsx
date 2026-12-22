import { ManagementAudience, type ManagementProps } from '@/components/timekeeping/ManagementAudience';
import { useLocationRulesApi } from '@/components/timekeeping/useLocationRulesApi';
import { useEffect, useRef, useState, type FormEvent, type ReactElement } from 'react';
import { Link } from 'react-router';
import { ChevronDown, Crosshair, MapPin, Search, SlidersHorizontal, X } from 'lucide-react';
import { LocationRulesSummary, PinSummary } from '@/components/timekeeping/LocationRulesSummary';
import { PageContainer } from '@/components/layout/PageContainer';
import { SitePinMap, SitePinPreviewMap } from '@/components/timekeeping/SitePinMap';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Dialog, DialogContent, DialogDescription, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { useCompany } from '@/contexts/CompanyContext';
import { ApiError } from '@/services/api';
import {
  ENFORCEMENT_LABELS,
  FEET_PER_METER,
  mapLink,
  radiusText,
  validatePinDraft,
  type LocationEnforcement,
  type LocationRules,
  type LocationRulesSite,
  type LocationUnavailableAction,
  type PlaceResult,
} from '@/services/timekeeping-location-rules';

type LoadState =
  | { status: 'loading' }
  | { status: 'ready'; rules: LocationRules }
  | { status: 'switched_off' }
  | { status: 'error'; message: string };

function errorCode(error: unknown): string | undefined {
  if (!(error instanceof ApiError) || !error.data || typeof error.data !== 'object') return undefined;
  const code = (error.data as { code?: unknown }).code;
  return typeof code === 'string' ? code : undefined;
}

function errorMessage(error: unknown, fallback: string): string {
  if (error instanceof ApiError && error.data && typeof error.data === 'object') {
    const raw = (error.data as { error?: unknown }).error;
    if (typeof raw === 'string' && raw) return raw;
  }
  return fallback;
}

function isNarrowPhoneViewport(): boolean {
  return typeof window !== 'undefined'
    && typeof window.matchMedia === 'function'
    && window.matchMedia('(max-width: 639px)').matches;
}

const ENFORCEMENT_HELP: Record<LocationEnforcement, string> = {
  off: 'Phone clock-ins never ask for a location. This is how the phone clock works today.',
  flag: 'Phone clock-ins ask for a location once and always save. Clock-ins away from a pinned site, or without a location, are flagged in team review.',
  require: 'Phone clock-ins at a pinned site must be inside its radius. A worker who is refused records the time they worked, and a reviewer approves it.',
};

/**
 * Applies a change to the loaded rules only while they are still the ones the
 * change was made against: a save that finishes after a company switch, or
 * alongside another save, can't overwrite newer state with a stale copy.
 */
type ApplyRules = (expectedCompanyId: number, change: (current: LocationRules) => LocationRules) => void;

function PolicyCard({ rules, onApply }: { rules: LocationRules; onApply: ApplyRules }): ReactElement {
  const timekeepingLocationRulesApi = useLocationRulesApi();
  const [enforcement, setEnforcement] = useState<LocationEnforcement>(rules.policy.enforcement);
  const [unavailable, setUnavailable] = useState<LocationUnavailableAction>(rules.policy.unavailable_action);
  const allowanceBounds = rules.accuracy_allowance_bounds ?? { min_meters: 0, max_meters: 250, default_meters: 100 };
  const savedAllowance = rules.policy.accuracy_allowance_meters ?? allowanceBounds.default_meters;
  const [allowance, setAllowance] = useState(String(savedAllowance));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [saved, setSaved] = useState(false);
  const hasPin = rules.sites.some((site) => site.status === 'active' && site.pin);
  const allowanceText = allowance.trim();
  const allowanceValue = /^\d{1,3}$/.test(allowanceText) ? Number(allowanceText) : null;
  const allowanceInvalid = allowanceValue === null || allowanceValue < allowanceBounds.min_meters || allowanceValue > allowanceBounds.max_meters;
  // The allowance shows, and counts, only while a location check is on: an
  // edit left in the hidden field is neither a change nor sent.
  const allowanceShown = enforcement !== 'off';
  const allowanceChanged = allowanceShown && !allowanceInvalid && allowanceValue !== savedAllowance;
  const changed = enforcement !== rules.policy.enforcement || unavailable !== rules.policy.unavailable_action || allowanceChanged;
  const needsPin = enforcement !== 'off' && !hasPin;
  const allowanceBlocks = allowanceShown && allowanceInvalid;
  const selectionRef = useRef({ enforcement, unavailable, allowance: allowanceValue });
  selectionRef.current = { enforcement, unavailable, allowance: allowanceValue };

  const save = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (saving) return;
    if (allowanceBlocks) {
      setError(`Enter a GPS accuracy allowance from ${allowanceBounds.min_meters} to ${allowanceBounds.max_meters} meters.`);
      return;
    }
    setSaving(true);
    setError(null);
    setSaved(false);
    try {
      // Sent only when it changed, so an unchanged allowance is never rewritten.
      const { policy } = await timekeepingLocationRulesApi.updatePolicy({
        enforcement,
        unavailable_action: unavailable,
        ...(allowanceChanged && allowanceValue !== null ? { accuracy_allowance_meters: allowanceValue } : {}),
      });
      onApply(rules.company_id, (current) => ({ ...current, policy }));
      const latest = selectionRef.current;
      // With the check off the allowance is hidden, so it can't disagree with what's shown.
      const allowanceMatches = latest.enforcement === 'off'
        || policy.accuracy_allowance_meters === undefined
        || policy.accuracy_allowance_meters === latest.allowance;
      if (policy.enforcement === latest.enforcement && policy.unavailable_action === latest.unavailable && allowanceMatches) {
        setSaved(true);
      }
    } catch (err) {
      setError(errorMessage(err, 'The policy was not saved. Try again.'));
    } finally {
      setSaving(false);
    }
  };

  return (
    <Card>
      <CardHeader>
        <CardTitle>Phone clock-in policy</CardTitle>
        <p className="text-sm text-neutral-600">
          Kiosk punches are not affected. The phone reads its location only at the clock-in tap, never in the background.
        </p>
      </CardHeader>
      <CardContent>
        <form className="space-y-4" onSubmit={(event) => { void save(event); }}>
          <fieldset className="space-y-2" disabled={saving}>
            <legend className="mb-1 text-sm font-semibold text-neutral-900">Location check</legend>
            {(['off', 'flag', 'require'] as const).map((value) => (
              <label key={value} className="flex min-h-11 cursor-pointer items-start gap-4 rounded-lg border border-neutral-200 p-4 has-[:checked]:border-primary-400 has-[:checked]:bg-primary-50/40 has-[:disabled]:cursor-not-allowed has-[:disabled]:opacity-60">
                <input
                  type="radio"
                  name="enforcement"
                  value={value}
                  className="mt-1"
                  disabled={saving}
                  checked={enforcement === value}
                  onChange={() => { setEnforcement(value); setSaved(false); }}
                />
                <span>
                  <span className="block font-semibold text-neutral-900">{ENFORCEMENT_LABELS[value]}</span>
                  <span className="block text-sm text-neutral-600">{ENFORCEMENT_HELP[value]}</span>
                </span>
              </label>
            ))}
          </fieldset>

          {enforcement === 'require' && (
            <fieldset className="space-y-2" disabled={saving}>
              <legend className="mb-1 text-sm font-semibold text-neutral-900">When a phone can&apos;t share a location</legend>
              <p className="text-sm text-neutral-600">The worker turned location off, or the phone couldn&apos;t find it in time.</p>
              {([
                ['block', 'Don\'t save the clock-in', 'The worker sees how to turn location on, or records the time they worked for review.'],
                ['flag', 'Save it and flag it for review', 'The clock-in saves, and team review shows it had no location.'],
              ] as const).map(([value, label, help]) => (
                <label key={value} className="flex min-h-11 cursor-pointer items-start gap-4 rounded-lg border border-neutral-200 p-4 has-[:checked]:border-primary-400 has-[:checked]:bg-primary-50/40 has-[:disabled]:cursor-not-allowed has-[:disabled]:opacity-60">
                  <input
                    type="radio"
                    name="unavailable_action"
                    value={value}
                    className="mt-1"
                    disabled={saving}
                    checked={unavailable === value}
                    onChange={() => { setUnavailable(value); setSaved(false); }}
                  />
                  <span>
                    <span className="block font-semibold text-neutral-900">{label}</span>
                    <span className="block text-sm text-neutral-600">{help}</span>
                  </span>
                </label>
              ))}
            </fieldset>
          )}

          {enforcement !== 'off' && (
            <div className="max-w-md">
              <Input
                id="location-accuracy-allowance"
                label="GPS accuracy allowance (meters)"
                className="w-32"
                inputMode="numeric"
                disabled={saving}
                value={allowance}
                onChange={(event) => { setAllowance(event.target.value); setSaved(false); }}
                error={allowanceInvalid ? `Use a whole number from ${allowanceBounds.min_meters} to ${allowanceBounds.max_meters}.` : undefined}
                helperText={`A phone's location can be off by a few meters. Each site's radius is widened by the accuracy the phone reports, up to this many meters (${allowanceBounds.min_meters} to ${allowanceBounds.max_meters}, ${allowanceBounds.default_meters} unless you change it).`}
              />
            </div>
          )}

          {enforcement !== 'off' && (
            <p className="rounded-lg bg-neutral-50 p-4 text-sm text-neutral-700">
              Workers see: &ldquo;{rules.worker_notice}&rdquo;
            </p>
          )}
          {needsPin && <Alert tone="warning">Pin at least one active site below before turning location rules on.</Alert>}

          <div className="flex max-w-full flex-nowrap items-center gap-4 overflow-x-auto">
            <Button type="submit" size="md" loading={saving} loadingLabel="Saving…" disabled={!changed || needsPin || allowanceBlocks} className="shrink-0">Save policy</Button>
            <p role="status" className="min-h-5 shrink-0 text-sm text-success-700">{saved && !changed && !allowanceBlocks ? 'Policy saved.' : ''}</p>
          </div>
          {error && <p role="alert" className="text-sm text-danger-600">{error}</p>}
          {rules.policy.updated_by_name && rules.policy.updated_at && (
            <p className="text-xs text-neutral-500">
              Last changed by {rules.policy.updated_by_name} on {new Date(rules.policy.updated_at).toLocaleString()}.
            </p>
          )}
        </form>
      </CardContent>
    </Card>
  );
}

interface PinDraft {
  latitude: string;
  longitude: string;
  radius: string;
  unit: 'm' | 'ft';
  label: string;
}

function draftFor(site: LocationRulesSite): PinDraft {
  return site.pin
    ? { latitude: String(site.pin.latitude), longitude: String(site.pin.longitude), radius: String(site.pin.radius_meters), unit: 'm', label: site.pin.label ?? '' }
    : { latitude: '', longitude: '', radius: '150', unit: 'm', label: '' };
}

interface PinSearchPanelProps {
  siteName: string;
  placeSearchAvailable: boolean;
  placeSearchProvider: LocationRules['place_search_provider'];
  inputId: string;
  query: string;
  results: PlaceResult[] | null;
  searching: boolean;
  searchError: string | null;
  locating: boolean;
  saving: boolean;
  compactResults?: boolean;
  onQueryChange: (value: string) => void;
  onSearch: (event: FormEvent) => Promise<void>;
  onChoose: (place: PlaceResult) => void;
  onUseMyLocation: () => void;
}

function PinSearchPanel({
  siteName,
  placeSearchAvailable,
  placeSearchProvider,
  inputId,
  query,
  results,
  searching,
  searchError,
  locating,
  saving,
  compactResults = false,
  onQueryChange,
  onSearch,
  onChoose,
  onUseMyLocation,
}: PinSearchPanelProps): ReactElement {
  return (
    <div className="min-w-0 space-y-4">
      {placeSearchAvailable && (
        <form
          className="space-y-2"
          onSubmit={(event) => { void onSearch(event); }}
          role="search"
          aria-label={`Search address or place for ${siteName}`}
        >
          <div className="flex flex-col gap-2 sm:flex-row sm:items-end">
            <div className="min-w-0 flex-1">
              <Input
                id={inputId}
                label="Search address or place"
                placeholder="Type a street address or business name…"
                value={query}
                maxLength={200}
                disabled={saving}
                onChange={(event) => onQueryChange(event.target.value)}
              />
            </div>
            <Button
              type="submit"
              variant="secondary"
              size="md"
              loading={searching}
              loadingLabel="Searching…"
              disabled={saving}
              className="shrink-0"
            >
              <span className="inline-flex items-center gap-2">
                <Search aria-hidden="true" className="size-4" />
                Search
              </span>
            </Button>
          </div>
        </form>
      )}
      <div className="flex max-w-full flex-nowrap items-center gap-2 overflow-x-auto">
        <Button
          type="button"
          variant="outline"
          size="md"
          loading={locating}
          loadingLabel="Finding you…"
          disabled={saving}
          onClick={onUseMyLocation}
          className="shrink-0"
        >
          <span className="inline-flex items-center gap-2">
            <Crosshair aria-hidden="true" className="size-4" />
            Use my current location
          </span>
        </Button>
      </div>
      {searchError && <p role="alert" className="text-sm text-danger-600">{searchError}</p>}
      {results && (
        results.length === 0 ? (
          <p className="text-sm text-neutral-600">
            No places matched. Try another street address, drag the pin on the map, or open Enter coordinates (advanced) below.
          </p>
        ) : (
          <div className="space-y-2">
            <ul
              className={compactResults ? 'max-h-48 space-y-2 overflow-y-auto pr-2' : 'space-y-2'}
              aria-label="Places found"
            >
              {results.map((place) => (
                <li key={`${place.latitude},${place.longitude},${place.label}`}>
                  <button
                    type="button"
                    disabled={saving}
                    className="flex min-h-11 w-full items-start gap-2 rounded-lg border border-neutral-200 bg-white p-4 text-left text-sm hover:border-primary-300 focus-visible:outline-2 focus-visible:outline-primary-500 disabled:cursor-not-allowed disabled:opacity-60"
                    onClick={() => onChoose(place)}
                  >
                    <MapPin aria-hidden="true" className="mt-1 size-4 shrink-0 text-primary-700" />
                    <span className="min-w-0 break-words">{place.label}</span>
                  </button>
                </li>
              ))}
            </ul>
            {placeSearchProvider === 'google' ? (
              <p className="whitespace-nowrap text-xs text-neutral-500" translate="no">Google Maps</p>
            ) : (
              <p className="text-xs text-neutral-500">
                Place results ©{' '}
                <a href="https://www.openstreetmap.org/copyright" target="_blank" rel="noreferrer noopener" className="underline underline-offset-2 hover:text-neutral-700">
                  OpenStreetMap contributors
                </a>.
              </p>
            )}
          </div>
        )
      )}
    </div>
  );
}

function SitePinEditor({
  site,
  rules,
  onSaved,
  onCancel,
  onSavingChange,
}: {
  site: LocationRulesSite;
  rules: LocationRules;
  onSaved: (site: LocationRulesSite) => void;
  onCancel: () => void;
  onSavingChange?: (saving: boolean) => void;
}): ReactElement {
  const timekeepingLocationRulesApi = useLocationRulesApi();
  const [draft, setDraft] = useState<PinDraft>(() => draftFor(site));
  const [touched, setTouched] = useState(false);
  const [coordsOpen, setCoordsOpen] = useState<boolean>(() => !rules.place_search_available && !site.pin);
  const [expanded, setExpanded] = useState(false);
  const [modalControlsOpen, setModalControlsOpen] = useState<boolean>(() => !isNarrowPhoneViewport());
  const [query, setQuery] = useState('');
  const [results, setResults] = useState<PlaceResult[] | null>(null);
  const [searching, setSearching] = useState(false);
  const [searchError, setSearchError] = useState<string | null>(null);
  const [locating, setLocating] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const expandButtonRef = useRef<HTMLButtonElement>(null);
  const expandedSnapshotRef = useRef<{ draft: PinDraft; touched: boolean } | null>(null);

  const validation = validatePinDraft(draft, rules.radius_bounds);
  const hasValidCoords = !validation.latitude && !validation.longitude;
  const valid = hasValidCoords && !validation.radius && validation.radiusMeters !== null;
  const showErrors = touched || draft.latitude !== '' || draft.longitude !== '';
  const hasCoordinateError = Boolean(showErrors && (validation.latitude || validation.longitude));
  const showCoordinates = coordsOpen || hasCoordinateError;
  const prefix = `site-${site.id}`;
  // Bumped by every edit, a cancel and an unmount, so a slow place search or
  // location read can't land on top of what the admin has done since.
  const editGeneration = useRef(0);
  const searchSeq = useRef(0);
  const locatingSeq = useRef(0);

  useEffect(() => () => {
    editGeneration.current += 1;
    searchSeq.current += 1;
    locatingSeq.current += 1;
  }, []);

  useEffect(() => {
    if (hasCoordinateError) setCoordsOpen(true);
  }, [hasCoordinateError]);

  useEffect(() => {
    if (!expanded || typeof document === 'undefined') return undefined;
    const previousOverflow = document.body.style.overflow;
    document.body.style.overflow = 'hidden';
    return () => {
      document.body.style.overflow = previousOverflow;
    };
  }, [expanded]);

  const update = (patch: Partial<PinDraft>): void => {
    if (saving) return;
    editGeneration.current += 1;
    searchSeq.current += 1;
    setSearching(false);
    setDraft((current) => ({ ...current, ...patch }));
  };

  const openExpandedModal = (): void => {
    expandedSnapshotRef.current = { draft: { ...draft }, touched };
    setModalControlsOpen(!isNarrowPhoneViewport());
    setExpanded(true);
  };

  const applyExpandedModal = (): void => {
    expandedSnapshotRef.current = null;
    setExpanded(false);
  };

  const discardExpandedModal = (): void => {
    const snapshot = expandedSnapshotRef.current;
    expandedSnapshotRef.current = null;
    if (snapshot) {
      editGeneration.current += 1;
      searchSeq.current += 1;
      setSearching(false);
      setResults(null);
      setSearchError(null);
      setDraft(snapshot.draft);
      setTouched(snapshot.touched);
    }
    setExpanded(false);
  };

  const handleQueryChange = (value: string): void => {
    searchSeq.current += 1;
    setQuery(value);
    setResults(null);
    setSearching(false);
    setSearchError(null);
  };

  const search = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (saving) return;
    if (query.trim().length < 3) {
      setSearchError('Type at least 3 characters of a place or address.');
      return;
    }
    const seq = ++searchSeq.current;
    const generation = editGeneration.current;
    setSearching(true);
    setSearchError(null);
    setResults(null);
    try {
      const response = await timekeepingLocationRulesApi.searchPlaces(query.trim());
      if (seq === searchSeq.current && generation === editGeneration.current) setResults(response.results);
    } catch (err) {
      if (seq === searchSeq.current && generation === editGeneration.current) {
        setSearchError(errorMessage(err, 'Place search did not answer. Enter the latitude and longitude instead.'));
      }
    } finally {
      if (seq === searchSeq.current) setSearching(false);
    }
  };

  const choose = (place: PlaceResult): void => {
    if (saving) return;
    searchSeq.current += 1;
    setSearching(false);
    update({ latitude: place.latitude.toFixed(6), longitude: place.longitude.toFixed(6), label: place.label.slice(0, 255) });
    setResults(null);
    setTouched(true);
    if (expanded && isNarrowPhoneViewport()) setModalControlsOpen(false);
  };

  const useMyLocation = (): void => {
    if (saving) return;
    if (!navigator.geolocation) {
      setSearchError('This browser cannot share its location. Search for the place or type the coordinates.');
      return;
    }
    const requestSeq = ++locatingSeq.current;
    setLocating(true);
    setSearchError(null);
    const generation = editGeneration.current;
    navigator.geolocation.getCurrentPosition(
      (position) => {
        if (requestSeq === locatingSeq.current) setLocating(false);
        // The admin typed, picked a place or cancelled while the phone was thinking.
        if (generation !== editGeneration.current) return;
        const { latitude, longitude } = position.coords;
        if (!Number.isFinite(latitude) || !Number.isFinite(longitude)) {
          setSearchError('Your location could not be read. Search for the place or type the coordinates.');
          return;
        }
        update({ latitude: latitude.toFixed(6), longitude: longitude.toFixed(6) });
        setTouched(true);
        if (expanded && isNarrowPhoneViewport()) setModalControlsOpen(false);
      },
      () => {
        if (requestSeq === locatingSeq.current) setLocating(false);
        if (generation !== editGeneration.current) return;
        setSearchError('Your location was not shared. Search for the place or type the coordinates.');
      },
      { enableHighAccuracy: true, timeout: 15000, maximumAge: 0 },
    );
  };

  const switchUnit = (unit: 'm' | 'ft'): void => {
    if (draft.unit === unit) return;
    const value = Number(draft.radius);
    const converted = Number.isFinite(value) && draft.radius.trim() !== ''
      ? String(Math.round(unit === 'ft' ? value * FEET_PER_METER : value / FEET_PER_METER))
      : draft.radius;
    update({ unit, radius: converted });
  };

  const save = async (event: FormEvent): Promise<void> => {
    event.preventDefault();
    if (saving) return;
    setTouched(true);
    if (validation.latitude || validation.longitude) setCoordsOpen(true);
    if (!valid || validation.radiusMeters === null) return;
    editGeneration.current += 1;
    searchSeq.current += 1;
    setSearching(false);
    setSaving(true);
    onSavingChange?.(true);
    setError(null);
    try {
      const response = await timekeepingLocationRulesApi.updatePin(site.id, {
        latitude: draft.latitude.trim(),
        longitude: draft.longitude.trim(),
        radius_meters: validation.radiusMeters,
        label: draft.label.trim() || null,
      });
      onSaved(response.site);
    } catch (err) {
      setError(errorMessage(err, 'The pin was not saved. Try again.'));
    } finally {
      onSavingChange?.(false);
      setSaving(false);
    }
  };

  const minFeet = Math.ceil(rules.radius_bounds.min_meters * FEET_PER_METER);
  const maxFeet = Math.floor(rules.radius_bounds.max_meters * FEET_PER_METER);
  const sliderMin = draft.unit === 'ft' ? minFeet : rules.radius_bounds.min_meters;
  const sliderMax = draft.unit === 'ft' ? maxFeet : rules.radius_bounds.max_meters;
  const parsedRadius = Number(draft.radius);
  const sliderValue = Number.isFinite(parsedRadius) && draft.radius.trim() !== ''
    ? Math.min(sliderMax, Math.max(sliderMin, Math.round(parsedRadius)))
    : sliderMin;

  const disabledHint = !valid
    ? (!hasValidCoords
      ? (draft.latitude.trim() === '' && draft.longitude.trim() === ''
        ? 'Drop a pin on the map or search an address first.'
        : 'Fix the highlighted coordinates above before saving.')
      : 'Enter a valid allowed distance before saving.')
    : null;

  return (
    <div className="mt-4 space-y-4 rounded-xl border border-neutral-200 bg-neutral-50/60 p-4">
      {!expanded && (
        <PinSearchPanel
          siteName={site.name}
          placeSearchAvailable={rules.place_search_available}
          placeSearchProvider={rules.place_search_provider}
          inputId={`${prefix}-place-search`}
          query={query}
          results={results}
          searching={searching}
          searchError={searchError}
          locating={locating}
          saving={saving}
          onQueryChange={handleQueryChange}
          onSearch={search}
          onChoose={choose}
          onUseMyLocation={useMyLocation}
        />
      )}

      <SitePinMap
        latitude={draft.latitude}
        longitude={draft.longitude}
        radiusMeters={validation.radiusMeters}
        disabled={saving}
        paused={expanded}
        onExpand={openExpandedModal}
        expandButtonRef={expandButtonRef}
        onPositionChange={(nextLatitude, nextLongitude) => {
          update({ latitude: nextLatitude, longitude: nextLongitude });
          setTouched(true);
        }}
      />

      <form className="space-y-4" onSubmit={(event) => { void save(event); }} noValidate>
        {hasValidCoords && (
          <div className="rounded-lg border border-neutral-200 bg-white p-4 text-sm text-neutral-700">
            <div className="flex flex-wrap items-start justify-between gap-2">
              <div className="min-w-0 space-y-1">
                {draft.label.trim() && (
                  <p className="break-words font-medium text-neutral-900">{draft.label.trim()}</p>
                )}
                <p className="tabular-nums text-neutral-600">
                  {Number(draft.latitude).toFixed(6)}, {Number(draft.longitude).toFixed(6)}
                  {validation.radiusMeters !== null ? ` · radius ${radiusText(validation.radiusMeters)}` : ''}
                </p>
              </div>
              <a
                href={mapLink({ latitude: Number(draft.latitude), longitude: Number(draft.longitude) })}
                target="_blank"
                rel="noreferrer noopener"
                className="inline-flex min-h-11 shrink-0 items-center font-semibold text-primary-700 underline underline-offset-4 sm:min-h-0"
              >
                Check it on a map
              </a>
            </div>
          </div>
        )}

        <div className="grid gap-4 sm:grid-cols-[1fr_auto] sm:items-start">
          <Input
            id={`${prefix}-radius`}
            label="Allowed distance from the pin"
            inputMode="numeric"
            value={draft.radius}
            disabled={saving}
            onChange={(event) => update({ radius: event.target.value })}
            error={validation.radius}
            helperText={draft.unit === 'm'
              ? `${rules.radius_bounds.min_meters} to ${rules.radius_bounds.max_meters.toLocaleString()} meters. Phones are often off by 10 to 50 m, so 100 to 200 m suits most sites.`
              : `${minFeet} to ${maxFeet.toLocaleString()} feet. Phones are often off by 30 to 150 ft, so 330 to 660 ft suits most sites.`}
          />
          <fieldset className="sm:pt-6" disabled={saving}>
            <legend className="sr-only">Distance unit</legend>
            <div className="inline-flex rounded-lg border border-neutral-300 bg-white p-1">
              {(['m', 'ft'] as const).map((unit) => (
                <label key={unit} className="inline-flex min-h-11 min-w-12 cursor-pointer items-center justify-center rounded-md px-3 text-sm font-semibold text-neutral-700 has-[:checked]:bg-primary-600 has-[:checked]:text-white has-[:disabled]:cursor-not-allowed has-[:disabled]:opacity-60 has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-primary-500">
                  <input
                    type="radio"
                    name={`${prefix}-unit`}
                    value={unit}
                    className="sr-only"
                    disabled={saving}
                    checked={draft.unit === unit}
                    onChange={() => switchUnit(unit)}
                  />
                  {unit === 'm' ? 'Meters' : 'Feet'}
                </label>
              ))}
            </div>
          </fieldset>
        </div>

        <Input
          id={`${prefix}-label`}
          label="Place name (optional)"
          maxLength={255}
          value={draft.label}
          disabled={saving}
          onChange={(event) => update({ label: event.target.value })}
          helperText="Shown to reviewers. Workers see the site name."
        />

        <div className="rounded-lg border border-neutral-200 bg-white">
          <button
            type="button"
            aria-expanded={showCoordinates}
            aria-controls={`${prefix}-coordinates`}
            onClick={() => setCoordsOpen((open) => (hasCoordinateError ? true : !open))}
            className="flex min-h-11 w-full items-center justify-between gap-2 rounded-lg px-4 py-2 text-left text-sm font-semibold text-neutral-800 hover:bg-neutral-50 focus-visible:outline-2 focus-visible:outline-primary-500"
          >
            <span>Enter coordinates (advanced)</span>
            <ChevronDown
              aria-hidden="true"
              className={`size-4 shrink-0 text-neutral-500 transition-transform duration-150 ${showCoordinates ? 'rotate-180' : ''}`}
            />
          </button>
          {showCoordinates && (
            <div id={`${prefix}-coordinates`} className="border-t border-neutral-200 p-4">
              <div className="grid gap-4 sm:grid-cols-2">
                <Input
                  id={`${prefix}-latitude`}
                  label="Latitude"
                  inputMode="decimal"
                  placeholder="13.474500"
                  value={draft.latitude}
                  disabled={saving}
                  onChange={(event) => update({ latitude: event.target.value })}
                  onBlur={() => setTouched(true)}
                  error={showErrors ? validation.latitude : undefined}
                />
                <Input
                  id={`${prefix}-longitude`}
                  label="Longitude"
                  inputMode="decimal"
                  placeholder="144.750500"
                  value={draft.longitude}
                  disabled={saving}
                  onChange={(event) => update({ longitude: event.target.value })}
                  onBlur={() => setTouched(true)}
                  error={showErrors ? validation.longitude : undefined}
                />
              </div>
            </div>
          )}
        </div>

        {valid && validation.radiusMeters !== null && (
          <p className="text-sm text-neutral-700">
            Clock-ins within {radiusText(validation.radiusMeters)} of this pin count as at {site.name}.
          </p>
        )}
        {disabledHint && (
          <p
            id={`${prefix}-save-hint`}
            className={`text-sm ${!hasValidCoords && (draft.latitude.trim() !== '' || draft.longitude.trim() !== '') ? 'text-danger-600' : 'text-neutral-600'}`}
          >
            {disabledHint}
          </p>
        )}
        {error && <p role="alert" className="text-sm text-danger-600">{error}</p>}
        <div className="flex max-w-full flex-nowrap items-center gap-2 overflow-x-auto">
          <Button
            type="submit"
            size="md"
            loading={saving}
            loadingLabel="Saving…"
            disabled={!valid}
            aria-describedby={disabledHint ? `${prefix}-save-hint` : undefined}
            className="shrink-0"
          >
            Save pin
          </Button>
          <Button
            type="button"
            variant="outline"
            size="md"
            disabled={saving}
            className="shrink-0"
            onClick={() => {
              editGeneration.current += 1;
              searchSeq.current += 1;
              onCancel();
            }}
          >
            Cancel
          </Button>
        </div>
      </form>

      <Dialog
        open={expanded}
        onOpenChange={(nextOpen) => {
          if (!nextOpen) discardExpandedModal();
        }}
        returnFocusRef={expandButtonRef}
      >
        <DialogContent className="dialog-wide dialog-center-mobile !mx-auto flex h-[calc(100dvh-2rem)] !max-h-[calc(100dvh-2rem)] w-full max-w-6xl flex-col !overflow-hidden !rounded-2xl !p-0 sm:h-[92dvh] sm:!max-h-[92dvh]">
          <div className="flex shrink-0 items-center justify-between gap-2 border-b border-neutral-200 px-4 py-2">
            <div className="min-w-0">
              <DialogTitle className="truncate">Set pin for {site.name}</DialogTitle>
              <DialogDescription className="hidden text-xs sm:block">
                Search an address, tap the map, or drag the pin to adjust the location and radius.
              </DialogDescription>
            </div>
            <Button
              type="button"
              variant="ghost"
              size="md"
              aria-label="Close expanded map"
              onClick={discardExpandedModal}
              className="min-h-11 min-w-11 shrink-0 p-2"
            >
              <X aria-hidden="true" className="size-5" />
            </Button>
          </div>

          <div className="flex shrink-0 items-center justify-between gap-2 border-b border-neutral-200 bg-neutral-50 px-4 py-2">
            <button
              type="button"
              aria-expanded={modalControlsOpen}
              aria-controls={`${prefix}-modal-controls`}
              onClick={() => setModalControlsOpen((open) => !open)}
              className="inline-flex min-h-11 shrink-0 items-center gap-2 rounded-lg border border-neutral-200 bg-white px-4 py-2 text-sm font-semibold text-neutral-800 hover:bg-neutral-50 focus-visible:outline-2 focus-visible:outline-primary-500"
            >
              <SlidersHorizontal aria-hidden="true" className="size-4 text-primary-700" />
              <span>Search &amp; distance</span>
              <ChevronDown
                aria-hidden="true"
                className={`size-4 text-neutral-500 transition-transform duration-150 ${modalControlsOpen ? 'rotate-180' : ''}`}
              />
            </button>
            <p className="min-w-0 truncate tabular-nums text-xs text-neutral-600">
              {hasValidCoords
                ? `${Number(draft.latitude).toFixed(6)}, ${Number(draft.longitude).toFixed(6)}${validation.radiusMeters !== null ? ` · ${radiusText(validation.radiusMeters)}` : ''}`
                : (validation.radiusMeters !== null ? `Radius ${radiusText(validation.radiusMeters)}` : 'Tap map to place pin')}
            </p>
          </div>

          <div className="relative flex min-h-0 flex-1 flex-col overflow-hidden">
            {modalControlsOpen && (
              <div
                id={`${prefix}-modal-controls`}
                className="absolute inset-x-0 top-0 z-10 max-h-full space-y-4 overflow-x-hidden overflow-y-auto border-b border-neutral-200 bg-white/95 p-4 shadow-md backdrop-blur-xs sm:static sm:z-auto sm:max-h-none sm:shrink-0 sm:overflow-visible sm:bg-neutral-50/70 sm:shadow-none"
              >
                <PinSearchPanel
                  siteName={site.name}
                  placeSearchAvailable={rules.place_search_available}
                  placeSearchProvider={rules.place_search_provider}
                  inputId={`${prefix}-modal-place-search`}
                  query={query}
                  results={results}
                  searching={searching}
                  searchError={searchError}
                  locating={locating}
                  saving={saving}
                  compactResults
                  onQueryChange={handleQueryChange}
                  onSearch={search}
                  onChoose={choose}
                  onUseMyLocation={useMyLocation}
                />

                <div className="grid gap-4 sm:grid-cols-[1fr_auto] sm:items-end">
                  <div className="min-w-0 space-y-2">
                    <div className="flex items-center justify-between gap-2 text-sm">
                      <label htmlFor={`${prefix}-modal-radius-slider`} className="font-semibold text-neutral-800">
                        Allowed distance
                      </label>
                      <span className="tabular-nums text-neutral-600">
                        {validation.radiusMeters !== null ? radiusText(validation.radiusMeters) : `${draft.radius || '—'} ${draft.unit}`}
                      </span>
                    </div>
                    <input
                      id={`${prefix}-modal-radius-slider`}
                      type="range"
                      min={sliderMin}
                      max={sliderMax}
                      step={draft.unit === 'ft' ? 10 : 5}
                      value={sliderValue}
                      disabled={saving}
                      onChange={(event) => update({ radius: event.target.value })}
                      className="h-11 w-full min-w-0 cursor-pointer accent-primary-700"
                    />
                    {validation.radius && <p role="alert" className="text-sm text-danger-600">{validation.radius}</p>}
                  </div>
                  <div className="flex max-w-full flex-nowrap items-end gap-2 overflow-x-auto">
                    <div className="w-24 shrink-0">
                      <Input
                        id={`${prefix}-modal-radius-input`}
                        label="Distance"
                        inputMode="numeric"
                        value={draft.radius}
                        disabled={saving}
                        onChange={(event) => update({ radius: event.target.value })}
                      />
                    </div>
                    <div className="inline-flex shrink-0 rounded-lg border border-neutral-300 bg-white p-1" role="group" aria-label="Distance unit in modal">
                      {(['m', 'ft'] as const).map((unit) => (
                        <button
                          key={unit}
                          type="button"
                          disabled={saving}
                          aria-pressed={draft.unit === unit}
                          onClick={() => switchUnit(unit)}
                          className={`inline-flex min-h-11 min-w-12 cursor-pointer items-center justify-center rounded-md px-3 text-sm font-semibold focus-visible:outline-2 focus-visible:outline-primary-500 disabled:cursor-not-allowed disabled:opacity-60 ${draft.unit === unit ? 'bg-primary-600 text-white' : 'text-neutral-700 hover:bg-neutral-50'}`}
                        >
                          {unit === 'm' ? 'Meters' : 'Feet'}
                        </button>
                      ))}
                    </div>
                  </div>
                </div>
              </div>
            )}

            <SitePinMap
              fillHeight
              hideCaption
              ariaLabel="Expanded OpenStreetMap pin picker"
              latitude={draft.latitude}
              longitude={draft.longitude}
              radiusMeters={validation.radiusMeters}
              disabled={saving}
              onPositionChange={(nextLatitude, nextLongitude) => {
                update({ latitude: nextLatitude, longitude: nextLongitude });
                setTouched(true);
              }}
            />
          </div>

          <div className="flex shrink-0 items-center justify-between gap-2 border-t border-neutral-200 bg-white px-4 py-2 sm:gap-4 sm:py-4">
            <div className="hidden min-w-0 flex-1 text-sm text-neutral-700 sm:block">
              {hasValidCoords ? (
                <>
                  <p className="truncate font-medium text-neutral-900">{draft.label.trim() || site.name}</p>
                  <p className="truncate text-xs text-neutral-600">Save pin after closing to apply.</p>
                </>
              ) : (
                <p className="truncate text-neutral-600">Tap the map or search an address to drop a pin.</p>
              )}
            </div>
            <div className="flex w-full shrink-0 flex-nowrap items-center justify-end gap-2 overflow-x-auto sm:w-auto">
              <Button type="button" variant="outline" size="md" onClick={discardExpandedModal} className="shrink-0">
                Cancel
              </Button>
              <Button type="button" variant="primary" size="md" onClick={applyExpandedModal} className="shrink-0">
                Use this pin
              </Button>
            </div>
          </div>
        </DialogContent>
      </Dialog>
    </div>
  );
}

function SitePinsCard({ rules, onApply }: { rules: LocationRules; onApply: ApplyRules }): ReactElement {
  const timekeepingLocationRulesApi = useLocationRulesApi();
  const [editing, setEditing] = useState<{ siteId: number; token: number } | null>(null);
  const [removingIds, setRemovingIds] = useState<Set<number>>(() => new Set());
  const [savingIds, setSavingIds] = useState<Set<number>>(() => new Set());
  const [error, setError] = useState<string | null>(null);
  const editTokenRef = useRef(0);
  const mutatingIdsRef = useRef<Set<number>>(new Set());
  const activeSites = rules.sites.filter((site) => site.status === 'active');
  const archivedCount = rules.sites.length - activeSites.length;

  const replace = (site: LocationRulesSite): void => {
    onApply(rules.company_id, (current) => ({
      ...current,
      sites: current.sites.map((row) => (row.id === site.id ? site : row)),
    }));
  };

  const setSiteSaving = (siteId: number, active: boolean): void => {
    if (active) mutatingIdsRef.current.add(siteId);
    else mutatingIdsRef.current.delete(siteId);
    setSavingIds((current) => {
      const next = new Set(current);
      if (active) next.add(siteId);
      else next.delete(siteId);
      return next;
    });
  };

  const startEditing = (siteId: number): void => {
    if (mutatingIdsRef.current.has(siteId)) return;
    const token = ++editTokenRef.current;
    setEditing({ siteId, token });
  };

  const remove = async (site: LocationRulesSite): Promise<void> => {
    if (mutatingIdsRef.current.has(site.id)) return;
    mutatingIdsRef.current.add(site.id);
    setRemovingIds((current) => new Set(current).add(site.id));
    setError(null);
    try {
      const response = await timekeepingLocationRulesApi.clearPin(site.id);
      replace(response.site);
    } catch (err) {
      setError(errorMessage(err, 'The pin was not removed. Try again.'));
    } finally {
      mutatingIdsRef.current.delete(site.id);
      setRemovingIds((current) => {
        const next = new Set(current);
        next.delete(site.id);
        return next;
      });
    }
  };

  return (
    <Card>
      <CardHeader>
        <CardTitle>Site pins</CardTitle>
        <p className="text-sm text-neutral-600">
          Only sites with a pin are checked. A worker who picks an unpinned site, or a site that isn&apos;t pinned yet, clocks in as before.
        </p>
      </CardHeader>
      <CardContent>
        {error && <Alert tone="error" className="mb-4">{error}</Alert>}
        {activeSites.length === 0 ? (
          <p className="text-sm text-neutral-600">
            No active sites yet. Add sites on <Link to={`/companies/${rules.company_id}/timekeeping-assignments`} className="font-semibold underline underline-offset-4">Schedules &amp; work choices</Link> first.
          </p>
        ) : (
          <ul className="divide-y divide-neutral-100">
            {activeSites.map((site) => {
              const isEditing = editing?.siteId === site.id;
              const isRemoving = removingIds.has(site.id);
              const isSaving = savingIds.has(site.id);
              const isBusy = isRemoving || isSaving;
              const sessionToken = isEditing ? editing.token : null;
              return (
                <li key={site.id} className="py-4">
                  <div className="flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
                    <div className="flex min-w-0 flex-1 flex-col gap-4 sm:flex-row sm:items-start">
                      {site.pin && !isEditing && (
                        <SitePinPreviewMap
                          latitude={site.pin.latitude}
                          longitude={site.pin.longitude}
                          radiusMeters={site.pin.radius_meters}
                          siteName={site.name}
                        />
                      )}
                      <div className="min-w-0 flex-1 space-y-1">
                        <div className="flex flex-wrap items-center gap-2">
                          <p className="font-semibold text-neutral-900">{site.name}</p>
                          {site.code && <span className="text-sm text-neutral-500">{site.code}</span>}
                          {site.pin ? <Badge variant="success">Pinned</Badge> : <Badge>No pin, not checked</Badge>}
                        </div>
                        {site.pin && <PinSummary pin={site.pin} />}
                      </div>
                    </div>
                    {!isEditing && (
                      <div className="flex max-w-full flex-nowrap items-center gap-2 overflow-x-auto sm:shrink-0">
                        <Button
                          type="button"
                          variant="secondary"
                          size="md"
                          loading={isSaving}
                          loadingLabel="Saving…"
                          disabled={isBusy}
                          className="shrink-0"
                          onClick={() => startEditing(site.id)}
                        >
                          {site.pin ? 'Change pin' : 'Add pin'}
                        </Button>
                        {site.pin && (
                          <Button
                            type="button"
                            variant="outline"
                            size="md"
                            loading={isRemoving}
                            loadingLabel="Removing…"
                            disabled={isBusy}
                            className="shrink-0"
                            onClick={() => { void remove(site); }}
                          >
                            Remove pin
                          </Button>
                        )}
                      </div>
                    )}
                  </div>
                  {isEditing && sessionToken !== null && (
                    <SitePinEditor
                      key={sessionToken}
                      site={site}
                      rules={rules}
                      onSavingChange={(active) => setSiteSaving(site.id, active)}
                      onCancel={() => setEditing((current) => (current?.token === sessionToken ? null : current))}
                      onSaved={(saved) => {
                        replace(saved);
                        setEditing((current) => (current?.token === sessionToken ? null : current));
                      }}
                    />
                  )}
                </li>
              );
            })}
          </ul>
        )}
        {archivedCount > 0 && (
          <p className="mt-4 text-xs text-neutral-500">{archivedCount} archived {archivedCount === 1 ? 'site is' : 'sites are'} not shown. Archived sites take no new clock-ins.</p>
        )}
      </CardContent>
    </Card>
  );
}

/** Site location rules for phone punches (p3.03, #876). */
export default function TimekeepingLocationRules({ audience = 'staff' }: ManagementProps) {
  return (
    <ManagementAudience value={audience}>
      <LocationRulesPage />
    </ManagementAudience>
  );
}

function LocationRulesPage() {
  const timekeepingLocationRulesApi = useLocationRulesApi();
  const { activeCompanyId } = useCompany();
  const [state, setState] = useState<LoadState>({ status: 'loading' });

  useEffect(() => {
    let cancelled = false;
    setState({ status: 'loading' });
    timekeepingLocationRulesApi.get().then(
      (rules) => { if (!cancelled) setState({ status: 'ready', rules }); },
      (error: unknown) => {
        if (cancelled) return;
        if (errorCode(error) === 'module_switched_off') setState({ status: 'switched_off' });
        else setState({ status: 'error', message: errorMessage(error, 'Site location rules did not load. Try again.') });
      },
    );
    return () => { cancelled = true; };
  }, [activeCompanyId, timekeepingLocationRulesApi]);

  const applyRules: ApplyRules = (expectedCompanyId, change) => {
    setState((prev) => (prev.status === 'ready' && prev.rules.company_id === expectedCompanyId
      ? { status: 'ready', rules: change(prev.rules) }
      : prev));
  };

  return (
    <PageContainer className="space-y-6">
      <div>
        <h1 className="text-2xl font-semibold">Site location rules</h1>
        <p className="text-sm text-muted-foreground">Where phone clock-ins count as on site, and what happens when they don&apos;t.</p>
      </div>
      {state.status === 'loading' && <p role="status" className="text-sm text-neutral-600">Loading…</p>}
      {state.status === 'switched_off' && <Alert tone="info">The phone clock is off for this company, so location rules don&apos;t apply.</Alert>}
      {state.status === 'error' && <Alert tone="error">{state.message}</Alert>}
      {state.status === 'ready' && (state.rules.can_manage ? (
        <>
          <SitePinsCard rules={state.rules} onApply={applyRules} />
          <PolicyCard rules={state.rules} onApply={applyRules} />
        </>
      ) : (
        <>
          <Alert tone="info">You can view these rules. Exit Sign in as to change them.</Alert>
          <LocationRulesSummary rules={state.rules} />
        </>
      ))}
    </PageContainer>
  );
}
