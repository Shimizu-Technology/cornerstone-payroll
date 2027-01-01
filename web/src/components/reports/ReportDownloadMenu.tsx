import { useId, useState } from 'react';
import { Braces, ChevronDown, Download, FileCheck2, FileSpreadsheet, FileText, Loader2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { usePopoverMenu } from '@/components/ui/use-popover-menu';
import { cn } from '@/lib/utils';

export interface ReportDownloadFormat {
  key: string;
  label: string;
  description?: string;
  kind: 'pdf' | 'spreadsheet' | 'data' | 'filing';
  loading?: boolean;
  onSelect: () => void | Promise<void>;
}

interface ReportDownloadMenuProps {
  formats: ReportDownloadFormat[];
  disabled?: boolean;
  buttonLabel?: string;
  className?: string;
  ariaLabel?: string;
}

export function ReportDownloadMenu({
  formats,
  disabled = false,
  buttonLabel = 'Export',
  className,
  ariaLabel,
}: ReportDownloadMenuProps) {
  const [open, setOpen] = useState(false);
  const menuId = useId();
  const triggerId = useId();
  const busy = formats.some((format) => format.loading);
  const { triggerRef, menuRef, initialFocus, closeMenu } = usePopoverMenu({
    open, setOpen, available: !disabled && !busy && formats.length >= 2,
  });

  if (formats.length === 0) return null;

  const runFormat = async (format: ReportDownloadFormat) => {
    closeMenu(true);
    await format.onSelect();
  };

  if (formats.length === 1) {
    const format = formats[0];
    return (
      <Button
        type="button"
        variant="outline"
        size="sm"
        onClick={() => void runFormat(format)}
        disabled={disabled || busy}
        className={cn('min-h-11 sm:min-h-0 sm:pointer-coarse:min-h-11', className)}
        aria-label={ariaLabel || `${buttonLabel} ${format.label}`}
      >
        {format.loading ? <Loader2 className="mr-1.5 h-3.5 w-3.5 animate-spin" /> : <Download className="mr-1.5 h-3.5 w-3.5" />}
        {buttonLabel}
      </Button>
    );
  }

  return (
    <div className={className}>
      <Button
        type="button"
        variant="outline"
        size="sm"
        className="min-h-11 sm:min-h-0 sm:pointer-coarse:min-h-11"
        ref={triggerRef}
        id={triggerId}
        onClick={() => {
          initialFocus.current = 'first';
          if (open) closeMenu();
          else setOpen(true);
        }}
        onKeyDown={(event) => {
          if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
            event.preventDefault();
            initialFocus.current = event.key === 'ArrowUp' ? 'last' : 'first';
            setOpen(true);
          }
        }}
        disabled={disabled || busy}
        aria-haspopup="menu"
        aria-controls={open ? menuId : undefined}
        aria-expanded={open}
        aria-label={ariaLabel || buttonLabel}
      >
        {busy ? <Loader2 className="mr-1.5 h-3.5 w-3.5 animate-spin" /> : <Download className="mr-1.5 h-3.5 w-3.5" />}
        {buttonLabel}
        <ChevronDown className="ml-1 h-3.5 w-3.5" />
      </Button>

      {open && (
        <div
          ref={menuRef}
          id={menuId}
          role="menu"
          aria-labelledby={triggerId}
          popover="manual"
          className="fixed m-0 overflow-y-auto overscroll-contain rounded-xl border border-neutral-200 bg-white p-1.5 shadow-xl shadow-neutral-900/10"
          style={{ inset: 'auto' }}
        >
          {formats.map((format) => (
            <button
              key={format.key}
              type="button"
              role="menuitem"
              tabIndex={-1}
              onClick={() => void runFormat(format)}
              className="flex w-full items-start gap-3 rounded-lg px-3 py-2.5 text-left transition-colors hover:bg-primary-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
            >
              <span className="mt-0.5 flex h-8 w-8 shrink-0 items-center justify-center rounded-lg bg-neutral-100 text-neutral-600">
                {format.kind === 'spreadsheet' && <FileSpreadsheet className="h-4 w-4" />}
                {format.kind === 'pdf' && <FileText className="h-4 w-4" />}
                {format.kind === 'data' && <Braces className="h-4 w-4" />}
                {format.kind === 'filing' && <FileCheck2 className="h-4 w-4" />}
              </span>
              <span className="min-w-0">
                <span className="block text-sm font-semibold text-neutral-900">{format.label}</span>
                {format.description && <span className="mt-0.5 block text-xs leading-4 text-neutral-500">{format.description}</span>}
              </span>
            </button>
          ))}
        </div>
      )}
    </div>
  );
}
