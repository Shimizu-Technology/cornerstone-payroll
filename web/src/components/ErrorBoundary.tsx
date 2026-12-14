import { Component, type ErrorInfo, type ReactNode } from 'react';
import { captureBoundaryError } from '@/lib/sentry';

export interface ErrorBoundaryFallbackProps {
  error: unknown;
  componentStack: string;
  resetError: () => void;
}

interface ErrorBoundaryProps {
  children?: ReactNode;
  fallback: ReactNode | ((props: ErrorBoundaryFallbackProps) => ReactNode);
  onError?: (error: unknown, componentStack: string) => void;
}

interface ErrorBoundaryState {
  hasError: boolean;
  error: unknown;
  componentStack: string | null;
}

/**
 * Catches a render error and shows the fallback, whether or not Sentry has
 * loaded. When it has (a DSN is configured), the error is reported the way
 * Sentry's own ErrorBoundary reports it, through the same scrubbing.
 */
export class ErrorBoundary extends Component<ErrorBoundaryProps, ErrorBoundaryState> {
  state: ErrorBoundaryState = { hasError: false, error: null, componentStack: null };

  static getDerivedStateFromError(error: unknown): Partial<ErrorBoundaryState> {
    return { hasError: true, error };
  }

  componentDidCatch(error: unknown, errorInfo: ErrorInfo): void {
    const componentStack = errorInfo.componentStack ?? '';
    captureBoundaryError(error, componentStack, Boolean(this.props.fallback));
    this.props.onError?.(error, componentStack);
    this.setState({ componentStack });
  }

  resetError = (): void => {
    this.setState({ hasError: false, error: null, componentStack: null });
  };

  render(): ReactNode {
    const { hasError, error, componentStack } = this.state;
    if (!hasError) return this.props.children;
    const { fallback } = this.props;
    return typeof fallback === 'function'
      ? fallback({ error, componentStack: componentStack ?? '', resetError: this.resetError })
      : fallback;
  }
}
