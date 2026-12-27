// When the W-2GU or 1099-NEC comes, and how the paper copy reaches the worker.
// The date is the server's (EmployeeProfiles::TaxFormsDue, which uses the
// year-end checklist's own YearEnd::FilingProgress.due_date): January 31, or
// the next weekday when that is a weekend. For 2026 forms that is Monday,
// February 1, 2027 (IRS Instructions for Forms W-2 and W-3 (2026); the
// 1099-NEC has the same January 31 date and weekend rule).
// The paper line follows the company's W-2 setting and the worker's own
// paperless answer: paper stops only when the server says it does.
import type { ReactElement } from 'react';
import { CalendarDays, Mail, MapPin, Smartphone } from 'lucide-react';
import { Link } from 'react-router';
import { useReadySession } from './contexts';
import { focusHeadingOnNextScreen } from './focus';
import type { DeliveryConsents } from './deliveryConsents';

import { taxFormDueText, type TaxFormKind } from './taxFormDue';

/** The due-date line on Tax forms. Nothing when the server didn't send a date. */
export function TaxFormDue({ kind }: { kind: TaxFormKind }): ReactElement | null {
  const { state } = useReadySession();
  const due = state.info.taxFormsDue;
  if (!due) return null;
  return (
    <p className="emp-inline-icon" data-testid={`tax-form-due-${kind}`}>
      <CalendarDays aria-hidden="true" className="size-5 shrink-0" />
      <span>{taxFormDueText(kind, due)}</span>
    </p>
  );
}

/** How the paper W-2GU reaches the worker, from the company's setting alone. `only`: paper is the only copy, so nothing "comes too". */
function W2DeliveryLine({ who, only }: { who: string; only: boolean }): ReactElement {
  const { state, isFormer } = useReadySession();
  const delivery = isFormer ? 'mailed_last' : state.info.w2Delivery;
  const copy = only ? 'It is' : 'Your paper copy is';
  if (delivery === 'mailed_last') {
    return <p className="emp-inline-icon"><Mail aria-hidden="true" className="size-5 shrink-0" />{copy} mailed to your last address on file.</p>;
  }
  if (delivery === 'mailed') {
    return (
      <p className="emp-inline-icon">
        <Mail aria-hidden="true" className="size-5 shrink-0" />
        {/* My info shows the address only while contact updates are on. */}
        <span>{copy} mailed to your home address. {state.info.features.profileRequests
          ? <Link to="/my-info" className="emp-link-inline" onClick={focusHeadingOnNextScreen}>Check your address</Link>
          : <>If you moved, tell {who}.</>}</span>
      </p>
    );
  }
  if (delivery === 'handed_out') {
    return <p className="emp-inline-icon"><MapPin aria-hidden="true" className="size-5 shrink-0" />{copy} handed out at work.</p>;
  }
  return <p className="text-neutral-700">{only ? '' : 'A paper copy comes too. '}To find out how it reaches you, ask {who}.</p>;
}

/**
 * The W-2GU paper line. Paper stops only for a worker who chose to get it in
 * the app and whose choice the server says is in effect (paperContinues false);
 * until then the paper copy comes the usual way, whatever they chose.
 * The page loads the answers and who to name once, for every card on it.
 */
export function W2PaperLine({ consents: { state: consents }, who, only = false }: { consents: DeliveryConsents; who: string; only?: boolean }): ReactElement | null {
  const { state } = useReadySession();
  // Forms on paper only: a paperless answer changes nothing until forms are in the app.
  if (only) return <div data-testid="w2-paper-line"><W2DeliveryLine who={who} only /></div>;
  // Say nothing about paper until the worker's own answer is in.
  if (state.info.features.deliveryConsent && consents.status === 'loading') return null;
  const item = state.info.features.deliveryConsent && consents.status === 'ready' ? consents.data.consents.find((row) => row.kind === 'w2gu') : undefined;
  if (item && !item.paperContinues) {
    return (
      <p className="emp-inline-icon" data-testid="w2-paper-line">
        <Smartphone aria-hidden="true" className="size-5 shrink-0" />
        You chose to get your W-2GU in this app, so no paper copy is sent.
      </p>
    );
  }
  return (
    <div className="space-y-1" data-testid="w2-paper-line">
      {item?.answer === 'paperless' && <p className="text-neutral-700">You chose to get your W-2GU in this app. A paper copy still comes for now:</p>}
      <W2DeliveryLine who={who} only={false} />
    </div>
  );
}

/** A contractor's 1099-NEC always comes on paper too: there is no paperless choice for it. */
export function ContractorPaperLine({ who }: { who: string }): ReactElement {
  return <p className="text-neutral-700" data-testid="nec-paper-line">A paper copy comes too. To find out how it reaches you, ask {who}.</p>;
}
