import type { ReactElement } from 'react';

/** Intake review while org.tax_practice.public_intake is off (#991): nothing to review, and why. */
export function IntakeQueueOff(): ReactElement {
  return (
    <div className="mx-auto max-w-6xl">
      <section className="rounded-2xl border border-neutral-200 bg-white p-5 sm:p-8">
        <h1 className="text-lg font-bold text-neutral-950">Online tax intake is off</h1>
        <p className="mt-2 text-sm leading-6 text-neutral-700">
          The review queue isn’t available while online tax intake is switched off. Once your organization turns it on, forms people send from your website or front desk show here for review.
        </p>
      </section>
    </div>
  );
}
