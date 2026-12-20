import { useCallback, useEffect, useRef, useState } from 'react';
import { Alert } from '@/components/ui/alert';
import { Card, CardContent } from '@/components/ui/card';
import { onboardingApi, type ContractorOnboardingState, type OnboardingAudience } from '@/services/onboarding-requests';
import { W9IntakePanel } from './W9IntakePanel';

interface ContractorOnboardingSectionProps {
  companyId: number;
  employeeId: number;
  audience: OnboardingAudience;
  readOnly?: boolean;
  /** Called after Engage, Close intake or Cancel request, so the page can reload the worker. */
  onEmployeeChanged?: () => void;
}

/**
 * Engage and Close intake for a pre-engagement contractor while the company's
 * digital W-9 is off. With it on, ContractorW9Section shows the same panel
 * beside sending and uploading.
 */
export function ContractorOnboardingSection({
  companyId, employeeId, audience, readOnly = false, onEmployeeChanged,
}: ContractorOnboardingSectionProps) {
  const [onboarding, setOnboarding] = useState<ContractorOnboardingState | null>(null);
  const [error, setError] = useState('');
  const latestLoadRef = useRef(0);

  const load = useCallback((signal?: AbortSignal) => {
    const requestId = ++latestLoadRef.current;
    const stale = () => signal?.aborted || requestId !== latestLoadRef.current;
    setError('');
    return onboardingApi.state(companyId, audience, employeeId, signal)
      .then(({ data }) => { if (!stale()) setOnboarding(data); })
      .catch((err: unknown) => {
        if (stale()) return;
        setOnboarding(null);
        // 403 and 404: not theirs to see, or form requests are off.
        const status = (err as { status?: number } | null)?.status;
        if (status !== 403 && status !== 404) {
          setError(err instanceof Error ? err.message : "This contractor's W-9 request could not be loaded.");
        }
      });
  }, [audience, companyId, employeeId]);

  useEffect(() => {
    const controller = new AbortController();
    void load(controller.signal);
    return () => controller.abort();
  }, [load]);

  const hasContent = onboarding && (onboarding.w9_intake || onboarding.open_request || onboarding.quarantined_at);
  if (!hasContent && !error) return null;
  return (
    <Card>
      <CardContent className="pt-6">
        {error && <Alert tone="error" role="alert">{error}</Alert>}
        {onboarding && (
          <W9IntakePanel companyId={companyId} employeeId={employeeId} audience={audience} onboarding={onboarding}
            readOnly={readOnly} canSendW9={false}
            onChanged={async () => {
              await load();
              onEmployeeChanged?.();
            }} />
        )}
      </CardContent>
    </Card>
  );
}
