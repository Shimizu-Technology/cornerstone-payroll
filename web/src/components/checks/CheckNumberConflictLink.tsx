import { Link } from 'react-router';
import type { RecordLink } from './paymentSaveQuestions';

/**
 * The link to the record that already uses a check number, as the server
 * named it in a check_number_conflict refusal. Every check-number worksheet
 * shows it the same way under its "not saved" message.
 */
export function CheckNumberConflictLink({ link, onOpen, className = '' }: { link: RecordLink | null; onOpen?: () => void; className?: string }) {
  if (!link) return null;
  return (
    <p className={`text-sm ${className}`}>
      <Link to={link.path} onClick={onOpen}
        className="inline-flex min-h-11 items-center font-semibold text-primary-800 underline underline-offset-2 sm:min-h-0">
        {link.label}
      </Link>
    </p>
  );
}
