import { forwardRef, type ButtonHTMLAttributes } from 'react';
import { LoaderCircle } from 'lucide-react';
import { cn } from '@/lib/utils';

type ButtonVariant = 'primary' | 'secondary' | 'outline' | 'ghost' | 'danger';
type ButtonAlias = 'default' | 'destructive';
const aliases: Record<ButtonAlias, ButtonVariant> = { default: 'primary', destructive: 'danger' };

export interface ButtonProps extends ButtonHTMLAttributes<HTMLButtonElement> {
  variant?: ButtonVariant | ButtonAlias;
  size?: 'sm' | 'md' | 'lg';
  loading?: boolean;
  loadingLabel?: string;
  /** Let a long label wrap onto more lines instead of staying on one. */
  wrap?: boolean;
}

const Button = forwardRef<HTMLButtonElement, ButtonProps>(
  ({ className, variant = 'primary', size = 'md', disabled, loading = false, loadingLabel, wrap = false, children, ...props }, ref) => {
    const baseStyles =
      'inline-flex items-center justify-center rounded-full font-semibold tracking-[-0.01em] transition-[background-color,border-color,color,box-shadow,transform] duration-150 ease-out focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 disabled:opacity-60 disabled:pointer-events-none active:scale-[0.97] motion-reduce:active:scale-100';

    const variants = {
      primary:
        'bg-primary-700 text-white hover:bg-primary-800',
      secondary:
        'border border-neutral-200 bg-white text-neutral-800 hover:border-neutral-300 hover:bg-neutral-50',
      outline:
        'border border-neutral-300 bg-white/80 text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60 hover:text-primary-800',
      ghost:
        'text-neutral-700 hover:bg-neutral-100 hover:text-neutral-950',
      danger: 'bg-danger-600 text-white hover:bg-danger-700',
    };

    const sizes = {
      sm: 'min-h-9 px-3.5 py-1.5 text-xs sm:min-h-0',
      // 40px from `sm` for every variant (a bordered button would otherwise be 42px) and 44px on
      // touch at every width, matching CONTROL_HEIGHT so a button beside an input lines up.
      md: 'min-h-11 px-4 py-2 text-sm sm:min-h-10 sm:pointer-coarse:min-h-11',
      lg: 'min-h-12 px-6 py-3 text-base sm:min-h-0',
    };

    return (
      <button
        ref={ref}
        className={cn(baseStyles, wrap ? 'whitespace-normal' : 'whitespace-nowrap', variants[variant === 'default' || variant === 'destructive' ? aliases[variant] : variant], sizes[size], className)}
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

export { Button };
