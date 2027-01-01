import { useId, type ReactElement, type ReactNode } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { cn } from '@/lib/utils';

interface TaxDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: string;
  description?: ReactNode;
  children: ReactNode;
  footer: ReactNode;
  busy?: boolean;
  wide?: boolean;
  /** Once it has gone and given the focus back. */
  onAfterClose?: () => void;
}

/** A form dialog whose header and footer stay put while only the body scrolls. */
export function TaxDialog({ open, onOpenChange, title, description, children, footer, busy = false, wide = false, onAfterClose }: TaxDialogProps): ReactElement {
  return (
    <Dialog open={open} onOpenChange={(next) => { if (!busy) onOpenChange(next); }} dismissOnEscape={!busy} onAfterClose={onAfterClose}>
      <DialogContent
        className={cn('dialog-center-mobile flex max-h-[calc(100dvh-2rem)] w-full flex-col overflow-hidden p-0', wide ? 'dialog-wide max-w-3xl' : 'max-w-xl')}
        style={{ marginInline: 'auto' }}
      >
        <DialogHeader className="shrink-0 border-b border-neutral-200 px-4 py-4 text-left sm:px-6">
          <DialogTitle className="text-lg font-bold text-neutral-950">{title}</DialogTitle>
          {description && <DialogDescription className="leading-6">{description}</DialogDescription>}
        </DialogHeader>
        <div className="min-h-0 flex-1 overflow-y-auto overflow-x-hidden px-4 py-4 sm:px-6">{children}</div>
        <div className="flex shrink-0 flex-col-reverse gap-2 border-t border-neutral-200 bg-white px-4 py-3 sm:flex-row sm:flex-wrap sm:justify-end sm:px-6 [&>button]:w-full sm:[&>button]:w-auto">
          {footer}
        </div>
      </DialogContent>
    </Dialog>
  );
}

interface SegmentedOption<T extends string> { value: T; label: string }

interface SegmentedProps<T extends string> {
  label: string;
  value: T;
  options: SegmentedOption<T>[];
  onChange: (value: T) => void;
  /** Hide the visible label (it stays for screen readers). */
  hideLabel?: boolean;
  disabled?: boolean;
}

/**
 * A single-choice chip row. On a narrow screen it scrolls sideways in one row
 * rather than wrapping (UI-01), and every chip is a 44px touch target.
 */
export function Segmented<T extends string>({ label, value, options, onChange, hideLabel = false, disabled = false }: SegmentedProps<T>): ReactElement {
  const labelId = useId();
  return (
    <div className="min-w-0">
      <p id={labelId} className={hideLabel ? 'sr-only' : 'mb-1.5 text-xs font-semibold text-neutral-600'}>{label}</p>
      <div role="radiogroup" aria-labelledby={labelId} data-scroll-row className="-m-1 flex gap-1.5 overflow-x-auto p-1 [scrollbar-width:none] [&::-webkit-scrollbar]:hidden">
        {options.map((option) => {
          const selected = option.value === value;
          return (
            <button
              key={option.value}
              type="button"
              role="radio"
              aria-checked={selected}
              disabled={disabled}
              onClick={() => onChange(option.value)}
              className={cn(
                'inline-flex min-h-11 shrink-0 items-center rounded-full border px-4 text-sm font-semibold transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 disabled:opacity-60 sm:min-h-10 sm:pointer-coarse:min-h-11',
                selected
                  ? 'border-primary-700 bg-primary-700 text-white'
                  : 'border-neutral-300 bg-white text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60',
              )}
            >
              {option.label}
            </button>
          );
        })}
      </div>
    </div>
  );
}

interface CheckboxRowProps {
  label: string;
  hint?: string;
  checked: boolean;
  onChange: (checked: boolean) => void;
  disabled?: boolean;
}

/** A checkbox with its label as one 44px tap target. */
export function CheckboxRow({ label, hint, checked, onChange, disabled = false }: CheckboxRowProps): ReactElement {
  const id = useId();
  return (
    <label htmlFor={id} className="flex min-h-11 cursor-pointer items-start gap-3 rounded-xl px-1 py-2.5 text-sm text-neutral-800">
      <input
        id={id}
        type="checkbox"
        className="mt-0.5 h-5 w-5 shrink-0 rounded border-neutral-300 text-primary-700 focus:ring-primary-500"
        checked={checked}
        disabled={disabled}
        onChange={(event) => onChange(event.target.checked)}
      />
      <span>
        <span className="font-medium">{label}</span>
        {hint && <span className="mt-0.5 block text-xs leading-5 text-neutral-600">{hint}</span>}
      </span>
    </label>
  );
}

/** A labelled section inside a form or detail card. */
export function FieldGroup({ title, children, className }: { title: string; children: ReactNode; className?: string }): ReactElement {
  return (
    <fieldset className={cn('space-y-3', className)}>
      <legend className="mb-1 text-sm font-bold text-neutral-950">{title}</legend>
      {children}
    </fieldset>
  );
}

/** A read-only label and value pair. */
export function DetailItem({ label, value }: { label: string; value: ReactNode }): ReactElement {
  return (
    <div className="min-w-0">
      <dt className="text-xs font-semibold text-neutral-600">{label}</dt>
      <dd className="mt-0.5 break-words text-sm text-neutral-950">{value}</dd>
    </div>
  );
}

interface ConfirmDialogProps {
  open: boolean;
  title: string;
  description: ReactNode;
  confirmLabel: string;
  busy: boolean;
  /** Something to know before confirming is still loading. */
  waiting?: boolean;
  error?: string;
  danger?: boolean;
  onCancel: () => void;
  onConfirm: () => void;
  children?: ReactNode;
}

/** Confirms a change that's hard to undo, and keeps the outcome in place if it fails. */
export function ConfirmDialog({ open, title, description, confirmLabel, busy, waiting = false, error, danger = false, onCancel, onConfirm, children }: ConfirmDialogProps): ReactElement {
  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onCancel(); }}
      busy={busy}
      title={title}
      footer={<>
        <Button type="button" variant="ghost" onClick={onCancel} disabled={busy}>Cancel</Button>
        <Button type="button" wrap variant={danger ? 'danger' : 'primary'} loading={busy} disabled={waiting} onClick={onConfirm}>{confirmLabel}</Button>
      </>}
    >
      <div className="space-y-3 text-sm leading-6 text-neutral-700">
        <div>{description}</div>
        {children}
        {error && <Alert tone="error">{error}</Alert>}
      </div>
    </TaxDialog>
  );
}
