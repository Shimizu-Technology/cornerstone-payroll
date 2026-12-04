import type { ReactNode } from 'react';

export function TwoStepSignInGuide({
  recovery,
  children,
}: {
  recovery: string;
  children?: ReactNode;
}) {
  return (
    <details className="rounded-xl border border-primary-100 bg-primary-50/60 px-3 text-sm text-neutral-800">
      <summary className="min-h-11 cursor-pointer rounded-md py-3 font-semibold text-neutral-900">
        How to set up two-step sign-in
      </summary>
      <div className="space-y-2 pb-3">
        <ol className="list-decimal space-y-1 pl-5">
          <li>
            Open <strong>Security &rarr; Two-step verification</strong>, add your mobile number for text codes,
            and enter the code sent to your phone.
          </li>
          <li>Save your backup codes somewhere other than your phone.</li>
          <li>Once text codes are set up, you can optionally add a passkey to skip the text next time.</li>
        </ol>
        <p>{recovery}</p>
        {children}
      </div>
    </details>
  );
}
