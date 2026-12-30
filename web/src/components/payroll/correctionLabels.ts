/** The correction buttons' labels, shared with the text that names them. */
export const REOPEN_UNPAID_LABEL = 'Reopen unpaid payroll';

export function voidRunLabel(isCorrection: boolean): string {
  return isCorrection ? 'Void This Correction Run' : 'Void This Pay Period';
}
