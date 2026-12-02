import { useId } from 'react';
import { Input } from '@/components/ui/input';
import { SIGNED_FORM_ACCEPT } from '@/services/signed-form-uploads';

export function W4ScanFields({
  selected, confirmed, disabled, onFile, onConfirm,
}: {
  selected: boolean;
  confirmed: boolean;
  disabled: boolean;
  onFile: (file: File | null) => void;
  onConfirm: (confirmed: boolean) => void;
}) {
  const id = useId();
  return (
    <div className="space-y-2">
      <label htmlFor={id} className="block text-sm font-semibold">Signed W-4 scan (optional)</label>
      <Input id={id} type="file" accept={SIGNED_FORM_ACCEPT} disabled={disabled} onChange={(event) => onFile(event.target.files?.[0] ?? null)} />
      <p className="text-sm text-neutral-700">Upload a legible PDF or image up to 10 MB. Keep the signed paper original.</p>
      {selected && <label className="flex min-h-11 items-center gap-2 text-sm">
        <input type="checkbox" checked={confirmed} disabled={disabled} onChange={(event) => onConfirm(event.target.checked)} />
        All pages and the signature are complete and legible.
      </label>}
    </div>
  );
}
