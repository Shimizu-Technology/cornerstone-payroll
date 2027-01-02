import type { ReactElement } from 'react';
import { Link } from 'react-router';
import { formatDate } from '@/lib/display-date';
import { returnFiledText, returnTitle, shortReturnTitle, stageStyle, taxReturnPath } from '@/lib/tax-practice';
import { cn } from '@/lib/utils';
import type { TaxPersonReference, TaxReturnSummary, TaxWorkflowStage } from '@/services/tax-practice';

const ARROW = "url(\"data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='12' height='12' fill='none' stroke='%23334155' stroke-width='2'%3E%3Cpath d='m3 4.5 3 3 3-3'/%3E%3C/svg%3E\")";

export function SelectBox({ checked, indeterminate = false, label, onChange, disabled = false }: {
  checked: boolean;
  indeterminate?: boolean;
  label: string;
  onChange: () => void;
  disabled?: boolean;
}): ReactElement {
  return (
    <label className="inline-flex min-h-11 min-w-11 shrink-0 cursor-pointer items-center justify-center rounded-lg focus-within:ring-2 focus-within:ring-primary-300 sm:min-h-9 sm:min-w-9 sm:pointer-coarse:min-h-11 sm:pointer-coarse:min-w-11">
      <input
        type="checkbox"
        aria-label={label}
        className="h-[1.125rem] w-[1.125rem] cursor-pointer rounded border-neutral-400 text-primary-700 focus:outline-none"
        checked={checked}
        disabled={disabled}
        ref={(element) => { if (element) element.indeterminate = indeterminate; }}
        onChange={onChange}
      />
    </label>
  );
}

export interface TaxReturnRowsProps {
  items: TaxReturnSummary[];
  stages: TaxWorkflowStage[];
  people: TaxPersonReference[];
  userId: number;
  /** Selects wait while a row saves or a bulk change runs. */
  busy: boolean;
  /** Rows on screen are about to change, so nothing can be picked. */
  selectionLocked: boolean;
  isSelected: (id: number) => boolean;
  pageFullySelected: boolean;
  pagePartlySelected: boolean;
  onToggle: (id: number) => void;
  onTogglePage: () => void;
  onStage: (item: TaxReturnSummary, stageId: string) => void;
  onPerson: (item: TaxReturnSummary, personId: string) => void;
}

const nameOf = (item: TaxReturnSummary): string => item.client_display_name ?? 'Tax client';

function DueDate({ item }: { item: TaxReturnSummary }): ReactElement {
  if (!item.due_on) return <span className="text-neutral-600">No due date</span>;
  if (item.late) return <span className="font-semibold text-danger-700">Late · {formatDate(item.due_on)}</span>;
  return <span className="text-neutral-800">{formatDate(item.due_on)}</span>;
}

/** The due date, and under it the day it was filed (a letter: answered), so a past date never reads as late. */
function DueAndFiled({ item }: { item: TaxReturnSummary }): ReactElement {
  const filed = returnFiledText(item);
  if (!filed) return <DueDate item={item} />;
  return <span className="inline-flex flex-col leading-tight">{item.due_on && <DueDate item={item} />}<span className="font-semibold text-success-800">{filed}</span></span>;
}

export function StatusPicker({ item, stages, busy, onStage }: Pick<TaxReturnRowsProps, 'stages' | 'busy' | 'onStage'> & { item: TaxReturnSummary }): ReactElement {
  const active = stages.filter((stage) => stage.is_active);
  // A stage that has been turned off still shows on the returns left in it.
  const own = item.stage && !active.some((stage) => stage.id === item.stage?.id) ? item.stage : null;
  return (
    <select
      aria-label={`Status for ${nameOf(item)}, ${shortReturnTitle(item)}`}
      data-return-picker={`status-${item.id}`}
      className="min-h-11 w-full min-w-0 cursor-pointer appearance-none truncate rounded-full border bg-size-[12px] bg-position-[right_0.5rem_center] bg-no-repeat py-0 pl-2.5 pr-6 text-base font-semibold focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500 focus-visible:ring-offset-1 disabled:cursor-not-allowed disabled:opacity-60 sm:min-h-[1.875rem] sm:text-[0.8125rem] sm:pointer-coarse:min-h-11"
      style={{ ...stageStyle(item.stage?.color), backgroundImage: ARROW }}
      value={item.stage ? String(item.stage.id) : ''}
      disabled={busy}
      onChange={(event) => onStage(item, event.target.value)}
    >
      {!item.stage && <option className="bg-white text-neutral-900" value="">No status yet</option>}
      {own && <option className="bg-white text-neutral-900" value={own.id}>{own.name}</option>}
      {active.map((stage) => <option className="bg-white text-neutral-900" key={stage.id} value={stage.id}>{stage.name}</option>)}
    </select>
  );
}

export function PersonPicker({ item, people, userId, busy, onPerson }: Pick<TaxReturnRowsProps, 'people' | 'userId' | 'busy' | 'onPerson'> & { item: TaxReturnSummary }): ReactElement {
  const me = people.find((person) => person.id === userId) ?? (item.assigned_to?.id === userId ? item.assigned_to : undefined);
  const others = people.filter((person) => person.id !== userId);
  const own = item.assigned_to?.id && item.assigned_to.id !== userId && !others.some((person) => person.id === item.assigned_to?.id) ? item.assigned_to : null;
  return (
    <select
      aria-label={`Person assigned to ${nameOf(item)}, ${shortReturnTitle(item)}`}
      data-return-picker={`person-${item.id}`}
      className={cn(
        'min-h-11 w-full min-w-0 cursor-pointer appearance-none truncate rounded-lg border border-neutral-300 bg-white bg-size-[12px] bg-position-[right_0.4rem_center] bg-no-repeat py-0 pl-2 pr-5 text-base hover:border-neutral-400 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-500 disabled:cursor-not-allowed disabled:opacity-60 sm:min-h-[1.875rem] sm:border-transparent sm:bg-transparent sm:text-sm sm:pointer-coarse:min-h-11',
        item.assigned_to?.id ? 'text-neutral-900' : 'text-neutral-600',
      )}
      style={{ backgroundImage: ARROW }}
      value={item.assigned_to?.id ? String(item.assigned_to.id) : ''}
      disabled={busy}
      onChange={(event) => onPerson(item, event.target.value)}
    >
      <option value="">Nobody yet</option>
      <option value={userId}>{me ? `${me.name} (Me)` : 'Me'}</option>
      {own && <option value={own.id ?? ''}>{own.name}</option>}
      {others.map((person) => <option key={person.id} value={person.id ?? ''}>{person.name}</option>)}
    </select>
  );
}

/**
 * The returns on one page of the list. With room, one line each; on a phone
 * or a narrow window, a compact card each, with the same facts and pickers.
 */
export function TaxReturnRows(props: TaxReturnRowsProps): ReactElement {
  const { items, selectionLocked, isSelected, pageFullySelected, pagePartlySelected, onToggle, onTogglePage } = props;
  const selectPage = (
    <SelectBox checked={pageFullySelected} indeterminate={pagePartlySelected} label="Select every return on this page" disabled={selectionLocked} onChange={onTogglePage} />
  );
  return (
    <div className="@container">
      <div className="@min-[54rem]:hidden">
        <div className="-mt-1 flex items-center pl-1 text-sm text-neutral-700">{selectPage}<span aria-hidden="true">Select this page</span></div>
        <ul className="space-y-2" aria-label="Returns">
          {items.map((item) => (
            <li key={item.id} data-return-row={item.id} className={cn('rounded-2xl border pb-2.5 pl-1 pr-3 pt-1', isSelected(item.id) ? 'border-primary-400 bg-primary-50' : 'border-neutral-200 bg-white')}>
              <div className="flex items-center gap-1">
                <SelectBox checked={isSelected(item.id)} label={`Select ${nameOf(item)} ${returnTitle(item)}`} disabled={selectionLocked} onChange={() => onToggle(item.id)} />
                <Link to={taxReturnPath(item.id)} className="flex min-h-11 min-w-0 flex-1 items-center rounded focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                  <span className="truncate font-semibold text-neutral-950">{nameOf(item)}</span>
                </Link>
                <span className="shrink-0 whitespace-nowrap text-right text-sm [&>span]:items-end"><DueAndFiled item={item} /></span>
              </div>
              <div className="pl-3">
                <p className="flex items-baseline justify-between gap-3 text-sm">
                  <span className="min-w-0 wrap-anywhere text-neutral-900">{item.next_step?.text}</span>
                  <span className="max-w-[45%] shrink-0 truncate text-neutral-600">{shortReturnTitle(item)}</span>
                </p>
                <div className="mt-2 grid grid-cols-[minmax(0,1.2fr)_minmax(0,1fr)] gap-2">
                  <StatusPicker item={item} {...props} />
                  <PersonPicker item={item} {...props} />
                </div>
              </div>
            </li>
          ))}
        </ul>
      </div>
      <div className="hidden overflow-clip rounded-2xl border border-neutral-200 bg-white @min-[54rem]:block">
        <table aria-label="Returns" className="w-full table-fixed border-separate border-spacing-0 text-left text-sm">
          <colgroup>
            <col className="w-10" /><col className="w-[17.5%]" /><col className="w-20" /><col /><col className="w-[10.25rem]" /><col className="w-[7.75rem]" /><col className="w-[7.75rem]" />
          </colgroup>
          <thead>
            <tr className="[&>th]:sticky [&>th]:top-(--app-sticky-top,0px) [&>th]:z-10 [&>th]:h-8 [&>th]:border-b [&>th]:border-neutral-200 [&>th]:bg-neutral-50 [&>th]:px-1.5 [&>th]:text-[0.8125rem] [&>th]:font-semibold [&>th]:text-neutral-700">
              <th scope="col" className="!px-0 text-center">{selectPage}</th>
              <th scope="col">Client</th><th scope="col">Return</th><th scope="col">Next step</th><th scope="col">Status</th><th scope="col" className="!pl-[0.9375rem]">Assigned to</th><th scope="col">Due</th>
            </tr>
          </thead>
          <tbody className="[&>tr:last-child>td]:border-b-0">
            {items.map((item) => (
              <tr key={item.id} data-return-row={item.id} className={cn('[&>td]:h-[2.6875rem] [&>td]:border-b [&>td]:border-neutral-200 [&>td]:px-1.5 [&>td]:py-0.5', isSelected(item.id) ? 'bg-primary-50' : 'hover:bg-neutral-50')}>
                <td className="!px-0 text-center">
                  <SelectBox checked={isSelected(item.id)} label={`Select ${nameOf(item)} ${returnTitle(item)}`} disabled={selectionLocked} onChange={() => onToggle(item.id)} />
                </td>
                <td>
                  <Link to={taxReturnPath(item.id)} title={nameOf(item)} className="flex min-h-9 items-center rounded font-semibold text-neutral-950 underline-offset-4 hover:text-primary-800 hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
                    <span className="truncate">{nameOf(item)}</span>
                  </Link>
                </td>
                <td className="truncate text-neutral-700" title={returnTitle(item)}>{shortReturnTitle(item)}</td>
                <td className="truncate text-neutral-900" title={item.next_step?.text}>{item.next_step?.text}</td>
                <td><StatusPicker item={item} {...props} /></td>
                <td><PersonPicker item={item} {...props} /></td>
                <td className="whitespace-nowrap text-[0.8125rem]"><DueAndFiled item={item} /></td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </div>
  );
}
