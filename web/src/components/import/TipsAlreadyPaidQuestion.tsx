import type { ReactElement } from 'react';

/** Asks whether staff already took home the tips in a client's sheet, and says what each answer does to their checks. */
export function TipsAlreadyPaidQuestion({ name, value, onChange, disabled, perPerson = false }: {
  name: string; value: boolean | null; onChange: (alreadyPaid: boolean) => void; disabled?: boolean;
  /** The sheet can answer for one person, and that answer is used for them. */
  perPerson?: boolean;
}): ReactElement {
  const answers: { paid: boolean; label: string; effect: string }[] = [
    { paid: true, label: 'Yes, they already have them', effect: 'The tips are taxed but not paid again on the check.' },
    { paid: false, label: 'No, pay them on the check', effect: 'The tips are taxed and added to what the check pays.' },
  ];
  return <fieldset className="text-sm">
    <legend className="font-semibold text-neutral-950">Did staff already get these tips?</legend>
    <div className="mt-1 grid gap-x-6 sm:grid-cols-2">
      {answers.map(answer => <label key={String(answer.paid)} className="flex min-h-11 cursor-pointer items-start gap-3 py-2">
        <input type="radio" name={name} className="mt-0.5 h-5 w-5 shrink-0" checked={value === answer.paid} disabled={disabled} onChange={() => onChange(answer.paid)} />
        <span><span className="block font-medium text-neutral-950">{answer.label}</span>
          <span className="block text-neutral-700">{answer.effect}</span></span>
      </label>)}
    </div>
    {perPerson && <p className="text-neutral-600">If the client’s sheet answers this for a person, their answer is used for that person.</p>}
  </fieldset>;
}
