// A pay-run error is reported as a toast. The inline panel stays only when it
// names people to fix (new-hire documents); failed employees list separately.
export function payRunErrorHasDetail({ documentBlockedEmployees }: { documentBlockedEmployees: readonly unknown[] }): boolean {
  return documentBlockedEmployees.length > 0;
}
