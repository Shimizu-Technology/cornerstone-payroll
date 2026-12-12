import { Component, type ErrorInfo, type ReactElement, type ReactNode } from 'react';
import { AlertCircle } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { captureException } from '@/lib/sentry';

export interface TaxPanelErrorBoundaryProps {
  children: ReactNode;
  /** Recovery card heading. Defaults to "This section ran into a problem. Nothing was lost." */
  title?: string;
  /** Recovery guidance shown below the heading. */
  description?: string;
  /** When this key changes, any caught error automatically resets. */
  resetKey?: string | number;
  /** Optional callback fired when the user clicks "Try again". */
  onRetry?: () => void;
  /** Optional error listener for telemetry or diagnostics. */
  onError?: (error: Error, info: ErrorInfo) => void;
}

interface TaxPanelErrorBoundaryState {
  hasError: boolean;
}

/**
 * Isolates unexpected render failures to a single Tax Practice panel so the
 * rest of the workspace and navigation stay usable.
 */
export class TaxPanelErrorBoundary extends Component<TaxPanelErrorBoundaryProps, TaxPanelErrorBoundaryState> {
  state: TaxPanelErrorBoundaryState = { hasError: false };

  static getDerivedStateFromError(): TaxPanelErrorBoundaryState {
    return { hasError: true };
  }

  componentDidCatch(error: Error, info: ErrorInfo): void {
    captureException(error);
    this.props.onError?.(error, info);
  }

  componentDidUpdate(prevProps: TaxPanelErrorBoundaryProps): void {
    if (this.state.hasError && prevProps.resetKey !== this.props.resetKey) {
      this.setState({ hasError: false });
    }
  }

  private handleRetry = (): void => {
    this.setState({ hasError: false });
    this.props.onRetry?.();
  };

  render(): ReactNode {
    if (!this.state.hasError) return this.props.children;

    const title = this.props.title ?? 'This section ran into a problem. Nothing was lost.';
    const description = this.props.description
      ?? 'Try loading this section again. If it keeps happening, refresh the page or use another part of the menu.';

    return (
      <section
        role="alert"
        className="rounded-2xl border border-neutral-200 bg-white p-5 sm:p-6"
      >
        <div className="flex items-start gap-3">
          <AlertCircle aria-hidden="true" className="mt-0.5 h-5 w-5 shrink-0 text-danger-600" />
          <div className="min-w-0 flex-1 space-y-2">
            <h2 className="text-base font-bold text-neutral-950">{title}</h2>
            <p className="text-sm leading-6 text-neutral-700">{description}</p>
            <div className="pt-1">
              <Button type="button" variant="outline" onClick={this.handleRetry}>
                Try again
              </Button>
            </div>
          </div>
        </div>
      </section>
    );
  }
}

export type TaxPanelErrorBoundaryElement = ReactElement<TaxPanelErrorBoundaryProps>;
