import { createContext } from 'react';
import { cn } from '@/lib/utils';

export type ButtonVariant = 'primary' | 'secondary' | 'outline' | 'ghost' | 'danger' | 'success' | 'warning';
export type ButtonAlias = 'default' | 'destructive';
export type ButtonSize = 'sm' | 'md' | 'lg';

const aliases: Record<ButtonAlias, ButtonVariant> = { default: 'primary', destructive: 'danger' };

const baseStyles =
  'inline-flex items-center justify-center rounded-full font-semibold tracking-[-0.01em] transition-[background-color,border-color,color,box-shadow,transform] duration-150 ease-out focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 focus-visible:ring-offset-2 disabled:opacity-60 disabled:pointer-events-none active:scale-[0.97] motion-reduce:active:scale-100';

// Every solid fill keeps white text at 4.5:1 or better.
const variants: Record<ButtonVariant, string> = {
  primary: 'bg-primary-700 text-white hover:bg-primary-800',
  secondary: 'border border-neutral-200 bg-white text-neutral-800 hover:border-neutral-300 hover:bg-neutral-50',
  outline: 'border border-neutral-300 bg-white/80 text-neutral-700 hover:border-primary-300 hover:bg-primary-50/60 hover:text-primary-800',
  ghost: 'text-neutral-700 hover:bg-neutral-100 hover:text-neutral-950',
  danger: 'bg-danger-600 text-white hover:bg-danger-700',
  // Approve, mark done: the positive action in a row.
  success: 'bg-success-700 text-white hover:bg-success-800',
  // Needs a look, override: an action that's allowed but deserves care.
  warning: 'bg-warning-700 text-white hover:bg-warning-800',
};

// Heights match the --ui-control-* tokens in theme.css: sm is 36px at every width and 44px on
// touch; md is 40px from `sm` (a bordered button would otherwise be 42px) and 44px on touch at
// every width, matching CONTROL_HEIGHT so a button beside an input lines up.
const sizes: Record<ButtonSize, string> = {
  sm: 'min-h-9 px-3.5 py-1.5 text-xs pointer-coarse:min-h-11',
  md: 'min-h-11 px-4 py-2 text-sm sm:min-h-10 sm:pointer-coarse:min-h-11',
  lg: 'min-h-12 px-6 py-3 text-base sm:min-h-0',
};

export interface ButtonShape {
  variant?: ButtonVariant | ButtonAlias;
  size?: ButtonSize;
  /** Let a long label wrap onto more lines instead of staying on one. */
  wrap?: boolean;
}

/** The classes a Button and a ButtonLink share. */
export function buttonClassName({ variant = 'primary', size = 'md', wrap = false }: ButtonShape, className?: string): string {
  const resolved = variant === 'default' || variant === 'destructive' ? aliases[variant] : variant;
  return cn(baseStyles, wrap ? 'whitespace-normal' : 'whitespace-nowrap', variants[resolved], sizes[size], className);
}

/** Set by ActionGroup: every button in the group takes this size, so a row never mixes heights. */
export const ActionGroupSizeContext = createContext<ButtonSize | null>(null);
