import type { ReactElement } from 'react';
import { MapPin } from 'lucide-react';
import { SitePinPreviewMap } from '@/components/timekeeping/SitePinMap';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import {
  ENFORCEMENT_LABELS,
  mapLink,
  radiusText,
  unavailableLabel,
  type LocationRules,
  type LocationRulesSite,
  type SitePin,
} from '@/services/timekeeping-location-rules';

export function PinSummary({ pin }: { pin: SitePin }): ReactElement {
  return (
    <div className="space-y-1 text-sm text-neutral-700">
      {pin.label && <p className="break-words">{pin.label}</p>}
      <p className="tabular-nums text-neutral-600">
        {pin.latitude.toFixed(6)}, {pin.longitude.toFixed(6)} · radius {radiusText(pin.radius_meters)}
      </p>
      <a href={mapLink(pin)} target="_blank" rel="noreferrer noopener" className="inline-flex min-h-11 items-center gap-1 font-semibold text-primary-700 underline underline-offset-4 sm:min-h-0">
        <MapPin aria-hidden="true" className="size-4" />
        Check the pin on a map
      </a>
    </div>
  );
}

function SiteRow({ site }: { site: LocationRulesSite }): ReactElement {
  return (
    <li className="py-4">
      <div className="flex min-w-0 flex-col gap-4 sm:flex-row sm:items-start">
        {site.pin && (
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
            {site.pin ? <Badge variant="success">Pinned</Badge> : <Badge variant="default">No pin, not checked</Badge>}
          </div>
          {site.pin && <PinSummary pin={site.pin} />}
        </div>
      </div>
    </li>
  );
}

/** Read-only view of the rules, for time supervisors and "Sign in as" sessions. */
export function LocationRulesSummary({ rules }: { rules: LocationRules }): ReactElement {
  const activeSites = rules.sites.filter((site) => site.status === 'active');
  return (
    <div className="space-y-6">
      <Card>
        <CardHeader>
          <CardTitle>Phone clock-in policy</CardTitle>
        </CardHeader>
        <CardContent className="space-y-2 text-sm text-neutral-700">
          <p><span className="font-semibold text-neutral-900">{ENFORCEMENT_LABELS[rules.policy.enforcement]}.</span> {rules.policy.description}</p>
          {rules.policy.enforcement === 'require' && <p>{unavailableLabel(rules.policy)}</p>}
          {rules.policy.enforcement !== 'off' && rules.policy.accuracy_allowance_meters != null && (
            <p data-testid="location-accuracy-allowance-summary">
              GPS accuracy allowance: up to {rules.policy.accuracy_allowance_meters} m added to each site&apos;s radius for the phone&apos;s reported accuracy.
            </p>
          )}
          {rules.policy.enforcement !== 'off' && (
            <p className="text-neutral-600">Workers see: &ldquo;{rules.worker_notice}&rdquo;</p>
          )}
        </CardContent>
      </Card>
      <Card>
        <CardHeader>
          <CardTitle>Site pins</CardTitle>
        </CardHeader>
        <CardContent>
          {activeSites.length === 0 ? (
            <p className="text-sm text-neutral-600">This company has no active sites yet.</p>
          ) : (
            <ul className="divide-y divide-neutral-100">
              {activeSites.map((site) => <SiteRow key={site.id} site={site} />)}
            </ul>
          )}
        </CardContent>
      </Card>
    </div>
  );
}
