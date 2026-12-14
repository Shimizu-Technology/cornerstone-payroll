import { createContext, useContext } from 'react';
import type { TaxPracticeContext as TaxPracticeContextValue } from '@/services/tax-practice';

const TaxPracticeContext = createContext<TaxPracticeContextValue | null>(null);

export const TaxPracticeContextProvider = TaxPracticeContext.Provider;

/** The signed-in staff member's Tax Practice context. Only pages inside the Tax shell call it. */
export function useTaxPractice(): TaxPracticeContextValue {
  const context = useContext(TaxPracticeContext);
  if (!context) throw new Error('useTaxPractice must be used inside the Tax Practice workspace');
  return context;
}

export function useIsTaxAdmin(): boolean {
  return useTaxPractice().tax_role === 'admin';
}
