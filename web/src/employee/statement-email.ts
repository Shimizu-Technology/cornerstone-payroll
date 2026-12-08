// Email one of your own pay stubs to yourself (#880):
//   POST /employee/statement_email { statement_id } -> { link: { pay_date, max_uses, expires_at, ... } }
// The link goes only to your verified email on file; nobody types an address.
import { EmployeeApiError, type EmployeeApi } from './api';

export interface StatementEmailSent {
  payDate: string;
  maxUses: number;
  expiresAt: string;
}

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : null;
}

export async function emailOwnStatement(api: EmployeeApi, linkId: string, statementId: string): Promise<StatementEmailSent> {
  const link = record(record(await api.request<unknown>('/employee/statement_email', {
    linkId, method: 'POST', body: { statement_id: statementId },
  }))?.link);
  const payDate = typeof link?.pay_date === 'string' ? link.pay_date : null;
  const expiresAt = typeof link?.expires_at === 'string' ? link.expires_at : null;
  const maxUses = typeof link?.max_uses === 'number' ? link.max_uses : null;
  if (!payDate || !expiresAt || maxUses === null) throw new EmployeeApiError('server');
  return { payDate, maxUses, expiresAt };
}

/** The one line shown after a try. Never says where the email went beyond "your email". */
export function statementEmailProblem(error: unknown): string {
  if (!(error instanceof EmployeeApiError)) return "Couldn't send the email. Try again.";
  switch (error.kind) {
    case 'invalid': return 'Add and confirm your email in My info first.';
    case 'rate_limited': return "You've emailed pay stubs as many times as you can for now. Try again tomorrow.";
    case 'resource_not_found': return "This pay stub can't be emailed. Download it instead.";
    case 'offline': return "You're offline. Connect to send the email.";
    case 'network': return "We couldn't reach the server. Check your Wi-Fi or signal.";
    default: return "Couldn't send the email. Try again.";
  }
}
