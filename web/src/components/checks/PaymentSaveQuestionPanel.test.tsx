// @vitest-environment jsdom

import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it } from 'vitest';
import { useState } from 'react';
import { MemoryRouter } from 'react-router';
import { PaymentSaveQuestionPanel } from './PaymentSaveQuestionPanel';
import type { DuplicatePayment, PaymentSaveQuestion } from './paymentSaveQuestions';

const existing: DuplicatePayment = {
  id: 77, check_number: '03145', description: 'GRT check for November 2026', amount: '3156.77',
  link: { path: '/checks-payments?payment=77', label: 'Open it' },
};
const duplicate = (token: string, message: string): PaymentSaveQuestion => ({
  kind: 'duplicate', message, existing, matches: [existing], token, askedAgain: token !== 'question-1',
});

let showQuestion: (question: PaymentSaveQuestion) => void = () => {};
function Harness({ initial }: { initial: PaymentSaveQuestion }) {
  const [question, setQuestion] = useState(initial);
  showQuestion = setQuestion;
  return <MemoryRouter><PaymentSaveQuestionPanel question={question} onAnswer={() => {}} onCancel={() => {}} /></MemoryRouter>;
}

describe('PaymentSaveQuestionPanel', () => {
  afterEach(() => { cleanup(); });

  it('keeps a reason typed into a new question before its effects have run', async () => {
    render(<Harness initial={duplicate('question-1', 'First question')} />);
    fireEvent.change(screen.getByLabelText('Why create another one?'), { target: { value: 'Old reason' } });

    // Show a new question the way a save response does (a normal-priority
    // update, outside act), and type into it as soon as it is on the page:
    // after React commits it but before React runs that render's effects.
    const previous = (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT;
    (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = false;
    let shownReason: string | null = null;
    try {
      await new Promise<void>((resolve) => {
        const observer = new MutationObserver(() => {
          if (!screen.queryByText('Second question')) return;
          observer.disconnect();
          const field = screen.getByLabelText('Why create another one?') as HTMLTextAreaElement;
          shownReason = field.value;
          fireEvent.change(field, { target: { value: 'Amended return' } });
          resolve();
        });
        observer.observe(document.body, { subtree: true, childList: true, characterData: true });
        showQuestion(duplicate('question-2', 'Second question'));
      });
      // Let any effect still pending from that render run.
      await new Promise((resolve) => setTimeout(resolve, 50));
    } finally {
      (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = previous;
    }
    await act(async () => {});

    expect(shownReason).toBe('');

    expect((screen.getByLabelText('Why create another one?') as HTMLTextAreaElement).value).toBe('Amended return');
    expect((screen.getByRole('button', { name: 'Create anyway' }) as HTMLButtonElement).disabled).toBe(false);
  });
});
