import { useCallback, useEffect, useRef, useState } from 'react';
import { checksApi, type CheckIssueReviewRow } from '@/services/api';

interface CheckIssueReview {
  rows: CheckIssueReviewRow[] | null;
  loading: boolean;
  error: string | null;
  /**
   * Loads the review again, for example after the server said a check changed.
   * The rows clear while it loads, so nothing can be confirmed against them;
   * resolves with the new rows (null when they didn't load or a newer load won).
   */
  reload: () => Promise<CheckIssueReviewRow[] | null>;
}

/**
 * The checks exactly as "Record issued" will record them: number, amount,
 * legal payee and mailing address, with the fingerprint the server checks.
 * A late answer for an older request or a closed dialog is dropped.
 */
export function useCheckIssueReview(payPeriodId: number, payrollItemIds: number[]): CheckIssueReview {
  const [rows, setRows] = useState<CheckIssueReviewRow[] | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const requestRef = useRef(0);
  const idsKey = payrollItemIds.join(',');

  const reload = useCallback(async (): Promise<CheckIssueReviewRow[] | null> => {
    const token = ++requestRef.current;
    setRows(null);
    setLoading(true);
    setError(null);
    try {
      const response = await checksApi.issueReview(payPeriodId, idsKey ? idsKey.split(',').map(Number) : []);
      if (token !== requestRef.current) return null;
      setRows(response.data.checks);
      return response.data.checks;
    } catch (err) {
      if (token === requestRef.current) {
        setError(err instanceof Error && err.message ? err.message : 'Could not load the checks to review.');
      }
      return null;
    } finally {
      if (token === requestRef.current) setLoading(false);
    }
  }, [idsKey, payPeriodId]);

  useEffect(() => {
    void reload();
    return () => { requestRef.current += 1; };
  }, [reload]);

  return { rows, loading, error, reload };
}
