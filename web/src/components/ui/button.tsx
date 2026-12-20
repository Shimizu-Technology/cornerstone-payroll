import { forwardRef, useContext, type ButtonHTMLAttributes, type HTMLAttributes, type ReactNode } from 'react';
import { Link, type LinkProps } from 'react-router';
import { LoaderCircle } from 'lucide-react';
import { cn } from '@/lib/utils';
import { ActionGroupSizeContext, buttonClassName, type ButtonShape, type ButtonSize } from './button-styles';

export interface ButtonProps extends ButtonHTMLAttributes<HTMLButtonElement>, ButtonShape {
  loading?: boolean;
  loadingLabel?: string;
}

const Button = forwardRef<HTMLButtonElement, ButtonProps>(
  ({ className, variant = 'primary', size = 'md', disabled, loading = false, loadingLabel, wrap = false, children, ...props }, ref) => {
    const groupSize = useContext(ActionGroupSizeContext);
    return (
      <button
        ref={ref}
        className={buttonClassName({ variant, size: groupSize ?? size, wrap }, className)}
        disabled={disabled || loading}
        aria-busy={loading || undefined}
        {...props}
      >
        {loadingLabel ? (
          <span className="grid min-w-0">
            <span className={cn('col-start-1 row-start-1 inline-flex items-center justify-center', loading && 'invisible')} aria-hidden={loading || undefined}>{children}</span>
            <span className={cn('col-start-1 row-start-1 inline-flex items-center justify-center gap-2', !loading && 'invisible')} aria-hidden={!loading || undefined}>
              <LoaderCircle aria-hidden="true" className={cn('h-4 w-4 shrink-0', loading && 'animate-spin motion-reduce:animate-none')} />
              {loadingLabel}
            </span>
          </span>
        ) : <>
          {loading && <LoaderCircle aria-hidden="true" className="mr-2 h-4 w-4 shrink-0 animate-spin motion-reduce:animate-none" />}
          {children}
        </>}
      </button>
    );
  }
);

Button.displayName = 'Button';

export type ButtonLinkProps = Omit<LinkProps, 'className'> & ButtonShape & {
  className?: string;
  /** Shown dimmed, with no address to open and no place in the Tab order. `aria-disabled` does the same. */
  disabled?: boolean;
};

/** What a disabled ButtonLink leaves out: the router's own props (not valid on a plain <a>) and anything that acts or takes focus. */
const NAVIGATION_PROPS: ReadonlySet<string> = new Set([
  'to', 'replace', 'state', 'reloadDocument', 'preventScrollReset', 'relative', 'viewTransition', 'discover', 'prefetch',
  'defaultShouldRevalidate', 'mask', 'onClick', 'tabIndex',
] satisfies (keyof LinkProps)[]);

/** A router link that looks exactly like a Button of the same variant and size. */
const ButtonLink = forwardRef<HTMLAnchorElement, ButtonLinkProps>(
  ({ className, variant = 'primary', size = 'md', wrap = false, disabled = false, 'aria-disabled': ariaDisabled, ...props }, ref) => {
    const groupSize = useContext(ActionGroupSizeContext);
    const classes = buttonClassName({ variant, size: groupSize ?? size, wrap }, className);
    if (disabled || ariaDisabled === true || ariaDisabled === 'true') {
      // No href, so a click, Enter, middle-click or "open in new tab" has nowhere to go.
      const anchorProps = Object.fromEntries(Object.entries(props).filter(([name]) => !NAVIGATION_PROPS.has(name)));
      return <a ref={ref} role="link" {...anchorProps} aria-disabled="true" className={classes} />;
    }
    return <Link ref={ref} className={classes} {...props} />;
  }
);

ButtonLink.displayName = 'ButtonLink';

export interface ActionGroupProps extends HTMLAttributes<HTMLDivElement> {
  /** Every Button and ButtonLink inside takes this size, so a row never mixes heights. */
  size?: ButtonSize;
  /** Give every button the same width (they wrap onto a new row, still equal, when space runs out). */
  equal?: boolean;
  /** Line the buttons up at the end of the row instead of the start. */
  align?: 'start' | 'end';
  children: ReactNode;
}

/**
 * A row of actions with one size and one 8px gap. Buttons stretch to the tallest in the row, so a
 * label that wraps never leaves its neighbours shorter. Give it an aria-label to name the group.
 */
function ActionGroup({ size = 'sm', equal = false, align = 'start', className, children, ...props }: ActionGroupProps) {
  return (
    <ActionGroupSizeContext.Provider value={size}>
      <div
        role="group"
        data-action-group=""
        className={cn(
          equal
            ? 'grid grid-cols-[repeat(auto-fit,minmax(min(100%,8rem),1fr))] items-stretch gap-2'
            : cn('flex flex-wrap items-stretch gap-2', align === 'end' && 'justify-end'),
          className,
        )}
        {...props}
      >
        {children}
      </div>
    </ActionGroupSizeContext.Provider>
  );
}

export { Button, ButtonLink, ActionGroup };
export type { ButtonSize, ButtonVariant } from './button-styles';
