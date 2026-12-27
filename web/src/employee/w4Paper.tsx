// A paper Form W-4, for when online signing is off: the official blank form
// from irs.gov and the person to give it to (round 1: "W-4 read-only with no
// blank form to download"). The same file the W-4 editions link to (W4FormEdition).
import type { ReactElement } from 'react';
import { ExternalLink } from 'lucide-react';
import { useWhoToTell } from './helpContacts';

export const BLANK_W4_URL = 'https://www.irs.gov/pub/irs-pdf/fw4.pdf';

export function PaperW4({ lead }: { lead?: string }): ReactElement {
  return <PaperW4Steps lead={lead} who={useWhoToTell()} />;
}

/** The same steps for a page that already knows who to name. */
export function PaperW4Steps({ who, lead = 'To change it, fill out a paper Form W-4' }: { who: string; lead?: string }): ReactElement {
  return (
    <div className="space-y-2" data-testid="paper-w4">
      <p className="text-neutral-700">{lead} and give it to {who}.</p>
      <a href={BLANK_W4_URL} target="_blank" rel="noreferrer" className="emp-btn emp-btn-secondary emp-narrow-button">
        <ExternalLink aria-hidden="true" className="size-5" />
        Blank Form W-4 (IRS, PDF)
      </a>
    </div>
  );
}
