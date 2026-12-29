import { useId, type ReactElement, type Ref } from 'react';
import { Textarea, type TextareaProps } from '@/components/ui/textarea';

// The label always names its textarea, including when a caller passes an id.
export function LabeledTextarea({ label, id, ref, ...props }: TextareaProps & { label: string; ref?: Ref<HTMLTextAreaElement> }): ReactElement {
  const generated = useId();
  const fieldId = id || generated;
  return <div className="space-y-1.5">
    <label htmlFor={fieldId} className="block text-xs font-medium text-neutral-600">{label}</label>
    <Textarea {...props} ref={ref} id={fieldId} />
  </div>;
}
