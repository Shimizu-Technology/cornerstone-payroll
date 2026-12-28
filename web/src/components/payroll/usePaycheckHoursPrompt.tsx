import { useEffect, useRef, useState } from 'react';
import type { ConfirmHighHours } from '@/services/api';
import { HighHoursDialog } from './HighHoursDialog';

type Question = Parameters<ConfirmHighHours>[0];

export function usePaycheckHoursPrompt() {
  const [question, setQuestion] = useState<Question | null>(null);
  const answer = useRef<((confirmed: boolean) => void) | null>(null);
  const inFlight = useRef(false);

  useEffect(() => () => {
    answer.current?.(false);
    answer.current = null;
  }, []);

  const confirmHighHours: ConfirmHighHours = nextQuestion => new Promise(resolve => {
    answer.current = resolve;
    setQuestion(nextQuestion);
  });

  const finish = (confirmed: boolean) => {
    const resolve = answer.current;
    answer.current = null;
    setQuestion(null);
    resolve?.(confirmed);
  };

  return {
    inFlight,
    confirmHighHours,
    dialog: <HighHoursDialog prompt={question ? [question] : null} onConfirm={() => finish(true)} onCancel={() => finish(false)} />,
  };
}
