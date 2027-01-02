import { useState, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { taxClientPath, validationMessage } from '@/lib/tax-practice';
import { taxPracticeApi, type TaxReturnDetail } from '@/services/tax-practice';
import { ReturnCard, WhenSeen } from './ReturnCard';
import { TaxConsentManager } from './TaxConsentManager';
import { CheckboxRow } from './TaxFormParts';
import { TaxPanelErrorBoundary } from './TaxPanelErrorBoundary';
import { TaxReturnClientEmails } from './TaxReturnClientEmails';
import { useSingleFlight } from './useSingleFlight';

interface Props {
  taxReturn: TaxReturnDetail;
  name: string;
  /** The address asked for the signed permissions, so they load at once. */
  consentsNow: boolean;
  /** Changes when a move or an ask may have put an email in line. */
  emailsKey: string;
  onSaved: (saved: TaxReturnDetail) => void;
  /** Something about the return changed on the server, without its answer. */
  onChanged: () => void;
}

/** Everything that reaches the client: this return in their portal, the emails it sends, and what they have signed. */
export function TaxReturnClientView({ taxReturn, name, consentsNow, emailsKey, onSaved, onChanged }: Props): ReactElement {
  const [busy, run] = useSingleFlight();
  const [failure, setFailure] = useState<string>();
  const shown = taxReturn.portal_visible === true;

  function save(input: { portal_visible: boolean } | { documents_enabled: boolean }): void {
    void run(async () => {
      setFailure(undefined);
      try {
        onSaved(await taxPracticeApi.updateReturn(taxReturn.id, input));
      } catch (error) {
        setFailure(`${validationMessage(error, 'That couldn’t be changed.').replace(/([^.!?])$/, '$1.')} Nothing was changed.`);
      }
    });
  }

  return (
    <ReturnCard part="client" title={`What ${name} can see`}>
      <div className="mt-1">
        <CheckboxRow
          label={`Show this ${taxReturn.return_type === 'notice' ? 'letter' : 'return'} to the client`}
          hint={shown
            ? `They see its progress, the documents you ask for and any files marked “Client can see it”.${taxReturn.bill_shared ? ' They see their bill too.' : ' They don’t see a bill.'}`
            : `Off. They see nothing about it in their portal.${taxReturn.bill_shared ? ' Showing it also shows their bill.' : ''}`}
          checked={shown}
          disabled={busy}
          onChange={(value) => save({ portal_visible: value })}
        />
        {shown && (
          <CheckboxRow
            label="Let them send files"
            hint="They can send what you ask for from their portal."
            checked={taxReturn.documents_enabled !== false}
            disabled={busy}
            onChange={(value) => save({ documents_enabled: value })}
          />
        )}
        {failure && <Alert tone="error">{failure}</Alert>}
      </div>
      <div className="mt-2 border-t border-neutral-200 pt-3">
        <TaxPanelErrorBoundary resetKey={emailsKey} title="Client emails couldn’t be shown. Nothing was lost.">
          <WhenSeen label="Show client emails">
            <TaxReturnClientEmails returnId={taxReturn.id} refreshKey={emailsKey} clientHref={taxClientPath(taxReturn.tax_client_id)} onChanged={onChanged} />
          </WhenSeen>
        </TaxPanelErrorBoundary>
      </div>
      <div className="mt-3 border-t border-neutral-200 pt-3">
        <TaxPanelErrorBoundary title="Signed permissions couldn’t be shown. Nothing was lost.">
          <WhenSeen now={consentsNow} label="Show signed permissions">
            <TaxConsentManager clientId={taxReturn.tax_client_id} returnId={taxReturn.id} returnYear={taxReturn.tax_year} title="Signed permissions" embedded />
          </WhenSeen>
        </TaxPanelErrorBoundary>
      </div>
    </ReturnCard>
  );
}
