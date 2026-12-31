import type { ReactElement } from 'react';
import { Link } from 'react-router';
import { Badge } from '@/components/ui/badge';
import { Card, CardContent, CardHeader } from '@/components/ui/card';
import { FirmScheduleDatesList } from '@/components/payroll/FirmSchedule';
import { formatDate, formatDateRange } from '@/lib/display-date';
import { clientRunPurposeLabel } from '@/lib/clientPayrollStatus';
import { clientPeriodState, type ClientPeriodState } from '@/lib/clientPeriodState';
import { stillNeededText } from '@/lib/payrollSubmissionFormat';
import { employeesPath, payRunPath, payRunsPath, w4ReviewsPath, w9ReviewsPath } from '@/lib/routes';
import type { ClientAttentionItem, ClientNextAction } from '@/services/api';
import { sentenceStart, useFirmName } from '@/hooks/useFirmName';

const PRIMARY_LINK = 'inline-flex min-h-11 items-center justify-center whitespace-nowrap rounded-full bg-primary-700 px-5 py-2.5 text-sm font-semibold text-white hover:bg-primary-800 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2';
const SECONDARY_LINK = 'inline-flex min-h-11 items-center justify-center whitespace-nowrap rounded-full border border-neutral-300 bg-white px-5 py-2.5 text-sm font-semibold text-neutral-900 hover:bg-neutral-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2';
const TEXT_LINK = 'inline-flex min-h-11 items-center font-semibold text-primary-800 underline';

const NOTHING_TO_DO = new Set(['files_sent', 'files_received', 'files_in_review', 'not_started', 'preparing', 'changes_requested']);

// Before the period ends and before anyone starts on it, the card says when it opens or gets prepared.
const NOTHING_YET = new Set(['not_open', 'not_started']);

// A server without client_state yet: the state its own action status means.
const OLDER_STATES: Record<string, string> = { files_sent: 'files_sent', approved: 'approved', changes_requested: 'changes_requested', being_prepared: 'preparing', not_open: 'not_open' };

function actionState(action: ClientNextAction, firm: string): ClientPeriodState {
  const older = action.kind === 'waiting_on_cornerstone' || action.kind === 'schedule_only' ? OLDER_STATES[action.status ?? ''] : undefined;
  return clientPeriodState({ ...action, client_state: action.client_state ?? older }, firm);
}

type ActionCopy = { eyebrow: string; title: string; body: string; link?: { to: string; label: string; primary: boolean } };

function filesPath(ref: string): string {
  return `/payroll-files/${encodeURIComponent(ref)}`;
}

// readOnly: a client viewer or a View As session, who can never act here.
function actionCopy(action: ClientNextAction, companyId: number, acceptsFiles: boolean, readOnly: boolean, firm: string): ActionCopy {
  const canAct = action.can_act === true;
  const state = actionState(action, firm);
  const Firm = sentenceStart(firm);
  switch (action.kind) {
    case 'approve_payroll':
      return {
        eyebrow: 'Next step',
        title: canAct ? 'Approve payroll' : 'Payroll is waiting for approval',
        body: canAct
          ? `${Firm} published a payroll preview. Review it and approve it, or ask for a change.`
          : readOnly
            ? `${Firm} published a payroll preview. A client manager approves it; you can view it.`
            : `${Firm} published a payroll preview. An authorized approver reviews and approves payroll.`,
        link: action.pay_period_id
          ? { to: payRunPath(companyId, action.pay_period_id), label: canAct ? 'Open payroll preview' : 'View payroll preview', primary: canAct }
          : undefined,
      };
    case 'send_files':
      if (action.status === 'files_requested') {
        const one = action.requested_count === 1;
        const files = one ? 'a file' : `${action.requested_count ?? 'some'} files`;
        return {
          eyebrow: 'Next step',
          title: canAct ? 'Send requested files' : `${Firm} requested files`,
          body: canAct
            ? `${Firm} asked for ${files} for this pay period and is waiting on ${one ? 'it' : 'them'}. Reply with ${one ? 'it' : 'them'} in the period’s conversation in Messages.`
            : `${Firm} asked for ${files} for this pay period. A client manager sends ${one ? 'it' : 'them'}; you can view the request in Messages.`,
          link: action.thread_id
            ? { to: `/messages?thread_id=${action.thread_id}`, label: canAct ? 'Send requested files' : 'View request in Messages', primary: canAct }
            : acceptsFiles && action.period_ref ? { to: filesPath(action.period_ref), label: 'Open pay period files', primary: canAct } : undefined,
        };
      }
      return {
        eyebrow: 'Next step',
        title: canAct ? 'Send payroll files' : 'Payroll files are due',
        body: canAct
          ? `This pay period is open. Send your payroll files so ${firm} can prepare payroll.`
          : 'This pay period is open for files. A client manager sends them; you can view the period.',
        link: action.period_ref
          ? { to: filesPath(action.period_ref), label: canAct ? 'Send payroll files' : 'View pay period files', primary: canAct }
          : undefined,
      };
    case 'waiting_on_cornerstone': {
      const needed = stillNeededText(action);
      if (needed && action.period_ref) {
        return {
          eyebrow: 'Next step',
          title: canAct ? 'Send what’s still needed' : 'Something is still needed',
          body: `${needed}. ${canAct ? 'Your files stay as you sent them.' : 'A client manager sends it; you can view the period.'}`,
          link: { to: filesPath(action.period_ref), label: canAct ? 'Add it now' : 'View pay period files', primary: canAct },
        };
      }
      const body = [state.sentence, NOTHING_TO_DO.has(state.key ?? '') && 'You don’t need to do anything right now.'].filter(Boolean).join(' ');
      // Without portal files there is nothing to open on the files page while the firm prepares payroll.
      const filesLink = action.period_ref && (acceptsFiles || action.status !== 'being_prepared')
        ? { to: filesPath(action.period_ref), label: action.status === 'files_sent' ? 'View what you sent' : 'Open pay period files', primary: false }
        : undefined;
      const link = action.pay_period_id
        ? { to: payRunPath(companyId, action.pay_period_id), label: state.key === 'changes_requested' ? 'View the draft' : 'View payroll preview', primary: false }
        : filesLink;
      return { eyebrow: 'Payroll status', title: `Waiting on ${firm}`, body, link };
    }
    case 'schedule_only':
      return {
        eyebrow: 'Coming up',
        title: 'Next payroll',
        body: state.sentence && !NOTHING_YET.has(state.key ?? '')
          ? state.sentence
          : acceptsFiles
            ? `This pay period opens for files on ${formatDate(action.opens_on)}. Nothing to send before then.`
            : `${Firm} prepares this payroll after the pay period ends.`,
      };
    default:
      return { eyebrow: 'Payroll', title: 'No payroll in progress', body: `${Firm} will set up the next pay period.` };
  }
}

// Green only when the client's part is done; preparing and change requests stay neutral.
function badgeVariant(action: ClientNextAction, highlighted: boolean): 'success' | 'info' | 'warning' | 'outline' {
  if (action.kind === 'waiting_on_cornerstone') {
    if (action.status === 'files_sent' || action.status === 'approved') return 'success';
    return action.status === 'being_prepared' ? 'info' : 'outline';
  }
  return highlighted ? 'warning' : 'outline';
}

/** B-04: the one next step the server chose for this company. */
export function ClientNextActionCard({ action, companyId, acceptsFiles, readOnly }: { action: ClientNextAction; companyId: number; acceptsFiles: boolean; readOnly: boolean }): ReactElement {
  const firm = useFirmName();
  const copy = actionCopy(action, companyId, acceptsFiles, readOnly, firm);
  const purposeLabel = action.kind === 'approve_payroll' ? clientRunPurposeLabel({ run_purpose: action.run_purpose }) : null;
  const range = action.start_date && action.end_date ? formatDateRange(action.start_date, action.end_date) : '';
  const state = actionState(action, firm);
  // The approval badge says who can approve; every other badge is the shared status.
  const badge = action.kind === 'approve_payroll' ? action.status_label : state.badge;
  const highlighted = action.can_act === true;
  return (
    <Card role="region" aria-labelledby="next-action-heading" className={highlighted ? 'border-primary-300 bg-primary-50/60' : undefined}>
      <CardHeader>
        <p className={`text-xs font-semibold uppercase tracking-[0.14em] ${highlighted ? 'text-primary-700' : 'text-neutral-600'}`}>{copy.eyebrow}</p>
        <h2 id="next-action-heading" className="mt-1 font-display text-xl font-bold tracking-tight text-neutral-950">{copy.title}</h2>
      </CardHeader>
      <CardContent className="space-y-4 text-sm">
        {range && (
          <div className="flex flex-wrap items-center gap-2">
            <p className="text-base font-semibold text-neutral-900">Payroll {range}</p>
            {purposeLabel && <Badge variant="info">{purposeLabel}</Badge>}
            {badge && <Badge variant={badgeVariant(action, highlighted)}>{badge}</Badge>}
          </div>
        )}
        <p className="text-neutral-700">{copy.body}</p>
        {action.firm_schedule ? (
          <section aria-labelledby="next-action-firm-dates" className="space-y-2">
            <h3 id="next-action-firm-dates" className="text-sm font-semibold text-neutral-900">Dates for this payday</h3>
            <FirmScheduleDatesList dates={action.firm_schedule} payDateExpected={action.pay_date_expected} />
          </section>
        ) : action.pay_date ? <p className="text-neutral-700">{state.payDateLabel} {formatDate(action.pay_date, { includeWeekday: true })}</p> : null}
        {copy.link && (
          <div className="flex flex-col sm:flex-row">
            <Link to={copy.link.to} className={copy.link.primary ? PRIMARY_LINK : SECONDARY_LINK}>{copy.link.label}</Link>
          </div>
        )}
      </CardContent>
    </Card>
  );
}

function plural(count: number, one: string, many: string): string {
  return `${count} ${count === 1 ? one : many}`;
}

function attentionRow(item: ClientAttentionItem, companyId: number, firm: string): { text: string; link: { to: string; label: string } } {
  switch (item.kind) {
    case 'payroll_approvals':
      return {
        text: `${plural(item.count, 'payroll preview', 'payroll previews')} waiting for approval`,
        link: {
          to: item.count === 1 && item.pay_period_id ? payRunPath(companyId, item.pay_period_id) : payRunsPath(companyId),
          label: item.can_act ? 'Review and approve' : 'View payroll',
        },
      };
    case 'employee_change_requests':
      return {
        text: `${plural(item.count, 'employee address change', 'employee address changes')} to review`,
        link: { to: '/change-requests', label: item.can_act ? 'Review address changes' : 'View change requests' },
      };
    case 'returned_employee_updates':
      return {
        text: `${plural(item.count, 'employee update', 'employee updates')} sent back by ${firm}`,
        link: { to: employeesPath(companyId, 'needs_attention=true'), label: item.can_act ? 'Fix employee updates' : 'View employees' },
      };
    case 'w4_reviews':
      return {
        text: `${plural(item.count, 'W-4', 'W-4s')} to review`,
        link: { to: w4ReviewsPath(companyId), label: 'Review W-4s' },
      };
    case 'w9_reviews':
      return {
        text: `${plural(item.count, 'contractor W-9', 'contractor W-9s')} to review`,
        link: { to: w9ReviewsPath(companyId), label: 'Review W-9s' },
      };
  }
}

/** B-04: everything waiting on the client, with the live pending count. */
export function ClientAttentionCard({ items, pendingChanges, companyId }: { items: ClientAttentionItem[]; pendingChanges: number; companyId: number }): ReactElement {
  const firm = useFirmName();
  return (
    <Card role="region" aria-labelledby="attention-heading">
      <CardHeader>
        <div className="flex flex-wrap items-center gap-2">
          <h2 id="attention-heading" className="font-display text-lg font-bold tracking-tight text-neutral-950">Needs your attention</h2>
          <Badge variant={pendingChanges ? 'warning' : 'outline'}>
            {/* One text run: the badge is a flex box, which drops a space that starts its own item. */}
            <span><span className="tabular-nums">{pendingChanges}</span>{` pending ${pendingChanges === 1 ? 'item' : 'items'}`}</span>
          </Badge>
        </div>
      </CardHeader>
      <CardContent className="text-sm">
        {items.length ? (
          <ul className="divide-y divide-neutral-100">
            {items.map(item => {
              const row = attentionRow(item, companyId, firm);
              return (
                <li key={item.kind} className="flex flex-col gap-1 py-2 first:pt-0 sm:flex-row sm:items-center sm:justify-between sm:gap-4">
                  <p className="font-medium text-neutral-900">{row.text}</p>
                  <Link className={TEXT_LINK} to={row.link.to}>{row.link.label}</Link>
                </li>
              );
            })}
          </ul>
        ) : <p className="text-neutral-700">Nothing needs your attention right now.</p>}
      </CardContent>
    </Card>
  );
}
