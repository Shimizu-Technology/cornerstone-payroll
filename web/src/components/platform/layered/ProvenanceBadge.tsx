import { Badge } from '@/components/ui/badge';
import type { ProvenanceKey } from '@/services/operating-profile';
import { PROVENANCE_LABELS, PROVENANCE_VARIANT, provenanceHelp } from './settingLabels';

/** Where a setting's value comes from, as a badge with its meaning for screen readers and on hover. */
export function ProvenanceBadge({ provenance, label }: { provenance: ProvenanceKey; label?: string }) {
  const text = label ?? PROVENANCE_LABELS[provenance] ?? provenance;
  return (
    <span title={provenanceHelp(provenance)} className="inline-flex">
      <Badge variant={PROVENANCE_VARIANT[provenance] ?? 'default'}>
        <span className="sr-only">Source: </span>{text}
      </Badge>
    </span>
  );
}
