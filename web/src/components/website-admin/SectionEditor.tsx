import { MediaPicker } from './WebsiteMediaLibrary';
import { useId, useState, type ReactElement } from 'react';
import { ArrowDown, ArrowUp, Plus, Trash2 } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { FORM_KIND_LABELS } from '@/lib/website-admin';
import {
  fieldMax, ITEM_LIMIT, linkProblem, newSection, SECTION_LIMIT, SECTION_SPECS, text, type FieldSpec, type SectionType, type Values,
} from '@/lib/website-sections';
import type { WebsiteFormKind, WebsiteListItem, WebsiteSection, WebsiteTemplateKey } from '@/website/types';

/** A square icon-only button at the 44px touch size (40px with a mouse); p-0! beats the button's own padding. */
const ICON_BUTTON = 'h-11 w-11 shrink-0 p-0! sm:h-10 sm:w-10 sm:pointer-coarse:h-11 sm:pointer-coarse:w-11';

function FieldInput({ spec, value, onChange, disabled }: { spec: FieldSpec; value: string; onChange: (value: string | number | undefined) => void; disabled: boolean }): ReactElement {
  const id = useId();
  const label = `${spec.label}${spec.required ? '' : ' (optional)'}`;
  if (spec.kind === 'photo' || spec.kind === 'hero_video') {
    return <MediaPicker label={label} value={Number(value) || undefined} kind={spec.kind} disabled={disabled} onChange={onChange} />;
  }
  if (spec.kind === 'long') {
    return (
      <div className="space-y-1.5">
        <label htmlFor={id} className={FIELD_LABEL}>{label}</label>
        <Textarea id={id} rows={3} maxLength={fieldMax(spec)} value={value} disabled={disabled} onChange={(event) => onChange(event.target.value)} />
      </div>
    );
  }
  const problem = spec.key === 'title' && spec.max === 120 && value.trim().length < 2
    ? 'Enter a video title of at least two characters.'
    : spec.kind === 'link' ? linkProblem(spec.key === 'apply_url' || spec.key === 'video_url' ? value : value.trim(), spec.key) : null;
  return (
    <Input
      id={id}
      label={label}
      value={value}
      maxLength={fieldMax(spec)}
      disabled={disabled}
      inputMode={spec.kind === 'link' ? 'url' : undefined}
      autoCapitalize={spec.kind === 'link' ? 'none' : undefined}
      spellCheck={spec.kind === 'link' ? false : undefined}
      error={problem ?? undefined}
      onChange={(event) => onChange(event.target.value)}
    />
  );
}

interface SectionListEditorProps {
  sections: WebsiteSection[];
  template: WebsiteTemplateKey;
  disabled: boolean;
  onChange: (sections: WebsiteSection[]) => void;
}

/** The sections of one page: edit, reorder, add and remove, all as structured fields. */
export function SectionListEditor({ sections, template, disabled, onChange }: SectionListEditorProps): ReactElement {
  const addId = useId();
  const [addType, setAddType] = useState<SectionType>('rich_text');
  const update = (index: number, next: Values) => onChange(sections.map((section, at) => (at === index ? next as unknown as WebsiteSection : section)));
  const move = (index: number, delta: number) => {
    const next = [...sections];
    const [moved] = next.splice(index, 1);
    next.splice(index + delta, 0, moved);
    onChange(next);
  };
  const formKinds = (Object.keys(FORM_KIND_LABELS) as WebsiteFormKind[]).filter((kind) => kind !== 'business_tax_inquiry' || template === 'accounting_tax_firm');

  return (
    <div className="space-y-4">
      {sections.length === 0 && <p className="text-sm text-neutral-600">This page has no sections yet. Add one below.</p>}
      <ol className="space-y-4">
        {sections.map((section, index) => {
          const spec = SECTION_SPECS[section.type];
          const values = section as unknown as Values;
          const items = Array.isArray(values.items) ? values.items as Values[] : [];
          return (
            <li key={section.id ?? `${section.type}-${index}`} className="min-w-0 rounded-xl border border-neutral-200 bg-white p-3 sm:p-4">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <h4 className="text-sm font-bold text-neutral-950">{index + 1}. {spec.label}</h4>
                <div className="flex gap-2">
                  <Button type="button" variant="outline" disabled={disabled || index === 0} aria-label={`Move section ${index + 1} up`} onClick={() => move(index, -1)} className={ICON_BUTTON}>
                    <ArrowUp aria-hidden="true" className="h-4 w-4" />
                  </Button>
                  <Button type="button" variant="outline" disabled={disabled || index === sections.length - 1} aria-label={`Move section ${index + 1} down`} onClick={() => move(index, 1)} className={ICON_BUTTON}>
                    <ArrowDown aria-hidden="true" className="h-4 w-4" />
                  </Button>
                  <Button type="button" variant="outline" disabled={disabled} aria-label={`Remove section ${index + 1}`} onClick={() => onChange(sections.filter((_, at) => at !== index))} className={ICON_BUTTON}>
                    <Trash2 aria-hidden="true" className="h-4 w-4" />
                  </Button>
                </div>
              </div>
              <div className="mt-3 grid gap-3 sm:grid-cols-2">
                {section.type === 'form_embed' && (
                  <Select
                    label="Which form"
                    value={text(values, 'form_kind') || 'contact'}
                    disabled={disabled}
                    onChange={(event) => update(index, { ...values, form_kind: event.target.value, topics: event.target.value === 'business_tax_inquiry' ? undefined : values.topics })}
                    options={formKinds.map((kind) => ({ value: kind, label: FORM_KIND_LABELS[kind] }))}
                  />
                )}
                {spec.fields.map((field) => (
                  <div key={field.key} className={field.kind === 'long' ? 'sm:col-span-2' : undefined}>
                    <FieldInput spec={field} value={text(values, field.key)} disabled={disabled} onChange={(value) => update(index, { ...values, [field.key]: value })} />
                  </div>
                ))}
              </div>
              {section.type === 'form_embed' && section.form_kind !== 'business_tax_inquiry' && (
                <label className="mt-3 block text-sm">Inquiry topics (optional, one per line, up to 12)
                  <Textarea rows={3} disabled={disabled} value={section.topics?.join('\n') ?? ''}
                    onChange={e => update(index, { ...values, topics: e.target.value ? e.target.value.split('\n') : undefined })} />
                </label>
              )}
              {section.type === 'contact_details' && <div className="mt-4 space-y-3">
                {section.phones?.map((phone, i) => {
                  const patch = (fields: Partial<typeof phone>) => update(index, { ...values, phones: section.phones?.map((entry, at) => at === i ? { ...entry, ...fields } : entry) });
                  return <fieldset disabled={disabled} key={i} className="grid min-w-0 gap-3 sm:grid-cols-2">
                    <Input label="Line label" maxLength={80} value={phone.label} onChange={e => patch({ label: e.target.value })} />
                    <Input label="Phone with country code" type="tel" value={phone.number} onChange={e => patch({ number: e.target.value })} />
                    <label><input type="checkbox" checked={!!phone.whatsapp} onChange={e => patch({ whatsapp: e.target.checked })} /> WhatsApp</label>
                    <Button type="button" variant="ghost" onClick={() => update(index, { ...values, phones: section.phones?.filter((_, at) => at !== i) })}>Remove line</Button>
                  </fieldset>;
                })}
                <Button type="button" variant="outline" disabled={disabled || (section.phones?.length ?? 0) >= 8}
                  onClick={() => update(index, { ...values, phones: [...(section.phones ?? []), { label: '', number: '' }] })}>Add phone line</Button>
              </div>}
              {spec.items && (
                <div className="mt-4 space-y-3">
                  {items.map((item, itemIndex) => (
                    <fieldset key={itemIndex} className="min-w-0 rounded-lg border border-neutral-200 bg-neutral-50/70 p-3">
                      <legend className="px-1 text-xs font-semibold text-neutral-700">{spec.items!.label} {itemIndex + 1}</legend>
                      <div className="grid gap-3 sm:grid-cols-2">
                        {spec.items!.fields.map((field) => (
                          <div key={field.key} className={field.kind === 'long' ? 'sm:col-span-2' : undefined}>
                            <FieldInput
                              spec={field}
                              value={text(item, field.key)}
                              disabled={disabled}
                              onChange={(value) => update(index, { ...values, items: items.map((entry, at) => (at === itemIndex ? { ...entry, [field.key]: value } : entry)) as WebsiteListItem[] })}
                            />
                          </div>
                        ))}
                      </div>
                      {section.type === 'team_roster' && <div className="mt-3 flex flex-wrap items-center gap-2">
                        <label className="mr-auto"><input type="checkbox" disabled={disabled} checked={item.featured === true}
                          onChange={e => update(index, { ...values, items: items.map((entry, at) => at === itemIndex ? { ...entry, featured: e.target.checked } : entry) })} /> Featured</label>
                        {[-1, 1].map(delta => <Button key={delta} type="button" variant="outline" disabled={disabled || !items[itemIndex + delta]}
                          onClick={() => {
                            const reordered = [...items];
                            reordered.splice(itemIndex + delta, 0, ...reordered.splice(itemIndex, 1));
                            update(index, { ...values, items: reordered });
                          }}>{delta < 0 ? 'Move up' : 'Move down'}</Button>)}
                      </div>}
                      <Button type="button" variant="ghost" disabled={disabled || items.length === 1} className="mt-2" onClick={() => update(index, { ...values, items: items.filter((_, at) => at !== itemIndex) })}>
                        <Trash2 aria-hidden="true" className="mr-2 h-4 w-4" />Remove {spec.items!.label.toLowerCase()} {itemIndex + 1}
                      </Button>
                    </fieldset>
                  ))}
                  <Button
                    type="button"
                    variant="outline"
                    disabled={disabled || items.length >= (section.type === 'photo_gallery' ? 12 : section.type === 'team_roster' ? 36 : ITEM_LIMIT)}
                    onClick={() => update(index, { ...values, items: [...items, Object.fromEntries(spec.items!.fields.filter((field) => field.required).map((field) => [field.key, '']))] })}
                  >
                    <Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add {spec.items.label.toLowerCase()}
                  </Button>
                </div>
              )}
            </li>
          );
        })}
      </ol>
      <div className="flex flex-col gap-2 rounded-xl border border-dashed border-neutral-300 p-3 sm:flex-row sm:items-end">
        <div className="min-w-0 flex-1">
          <label htmlFor={addId} className={FIELD_LABEL}>Add a section</label>
          <Select id={addId} value={addType} disabled={disabled || sections.length >= SECTION_LIMIT} onChange={(event) => setAddType(event.target.value as SectionType)}
            options={(Object.keys(SECTION_SPECS) as SectionType[]).map((type) => ({ value: type, label: SECTION_SPECS[type].label }))} />
        </div>
        <Button type="button" variant="outline" disabled={disabled || sections.length >= SECTION_LIMIT} onClick={() => onChange([...sections, newSection(addType, sections)])}>
          <Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add section
        </Button>
      </div>
    </div>
  );
}
