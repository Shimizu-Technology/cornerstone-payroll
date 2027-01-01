/** "Already paid this?" on a payday: a plain link, so it doesn't compete with Prepare. */
export function AlreadyPaidButton({ onClick, busy = false }: { onClick: () => void; busy?: boolean }) {
  return <button type="button" onClick={onClick} disabled={busy}
    className="mt-1 inline-flex min-h-11 items-center rounded-lg px-1 text-sm font-semibold text-primary-800 underline underline-offset-2 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 sm:min-h-9">{busy ? 'Opening…' : 'Already paid this?'}</button>;
}
