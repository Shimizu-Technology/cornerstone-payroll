import { useId, useState, type ReactNode } from 'react';
import { Link } from 'react-router';
import { MoreHorizontal } from 'lucide-react';
import { cn } from '@/lib/utils';
import { Button, type ButtonProps } from './button';
import { usePopoverMenu } from './use-popover-menu';

export interface ActionMenuItem {
  key: string;
  label: string;
  /** Full name for screen readers, when the label alone doesn't say which record it acts on. */
  ariaLabel?: string;
  icon?: ReactNode;
  tone?: 'default' | 'danger';
  /** Why this can't be done yet. The item stays listed, says why, and does nothing. */
  unavailable?: string;
  /** Opens a page instead of acting here. */
  to?: string;
  /** Gets the menu's button, for an action that opens a dialog and returns focus on close. */
  onSelect?: (trigger: HTMLButtonElement | null) => void;
}

/** A row's or page's less common actions, behind one "More" button. */
export function ActionMenu({ items, label = 'More', ariaLabel, menuLabel, size = 'sm', className, disabled = false }: {
  items: ActionMenuItem[];
  label?: string;
  ariaLabel?: string;
  menuLabel: string;
  size?: ButtonProps['size'];
  className?: string;
  disabled?: boolean;
}) {
  const [open, setOpen] = useState(false);
  const menuId = useId();
  const { triggerRef, menuRef, initialFocus, closeMenu } = usePopoverMenu({ open, setOpen, available: !disabled && items.length > 0 });
  if (items.length === 0) return null;

  const itemClass = (item: ActionMenuItem) => cn(
    'flex min-h-11 w-full items-center gap-2.5 rounded-lg px-3 py-2 text-left text-sm font-semibold focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300',
    item.unavailable ? 'cursor-not-allowed text-neutral-500' : item.tone === 'danger' ? 'text-danger-700 hover:bg-danger-50' : 'text-neutral-800 hover:bg-neutral-100',
  );
  const content = (item: ActionMenuItem) => <>
    {item.icon && <span className="shrink-0" aria-hidden="true">{item.icon}</span>}
    <span className="min-w-0">
      {item.label}
      {item.unavailable && <span className="block text-xs font-normal text-neutral-600">{item.unavailable}</span>}
    </span>
  </>;

  return (
    <div className={className}>
      <Button ref={triggerRef} type="button" variant="outline" size={size} className="w-full" disabled={disabled}
        aria-haspopup="menu" aria-expanded={open} aria-controls={open ? menuId : undefined} aria-label={ariaLabel}
        onClick={() => {
          initialFocus.current = 'first';
          if (open) closeMenu();
          else setOpen(true);
        }}
        onKeyDown={(event) => {
          if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp') return;
          event.preventDefault();
          initialFocus.current = event.key === 'ArrowUp' ? 'last' : 'first';
          setOpen(true);
        }}>
        <MoreHorizontal className="mr-1.5 h-4 w-4" aria-hidden="true" /> {label}
      </Button>
      {open && (
        <div ref={menuRef} id={menuId} role="menu" aria-label={menuLabel} popover="manual" style={{ inset: 'auto' }}
          className="fixed m-0 overflow-y-auto overscroll-contain rounded-xl border border-neutral-200 bg-white p-1.5 shadow-xl shadow-neutral-900/10">
          {items.map((item) => item.to && !item.unavailable
            ? <Link key={item.key} role="menuitem" tabIndex={-1} to={item.to} aria-label={item.ariaLabel} className={itemClass(item)} onClick={() => closeMenu()}>{content(item)}</Link>
            : <button key={item.key} type="button" role="menuitem" tabIndex={-1} aria-label={item.unavailable ? undefined : item.ariaLabel} aria-disabled={item.unavailable ? true : undefined}
              className={itemClass(item)}
              onClick={() => {
                if (item.unavailable) return;
                closeMenu(true);
                item.onSelect?.(triggerRef.current);
              }}>{content(item)}</button>)}
        </div>
      )}
    </div>
  );
}
