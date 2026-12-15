import { useState, type MouseEvent, type ReactElement } from 'react';
import { Segmented } from '@/components/tax/TaxFormParts';
import { cn } from '@/lib/utils';
import { PublicWebsite } from '@/website/PublicWebsite';
import type { WebsiteSiteData } from '@/website/types';

/** A path the preview's own links use; it never becomes the app's address. */
const PREVIEW_ROOT = '/website-editor-preview';

export type PreviewWidth = 'desktop' | 'phone';

interface WebsitePreviewProps {
  data: WebsiteSiteData;
  width: PreviewWidth;
  onWidthChange: (width: PreviewWidth) => void;
  /** The previewed page's path below the site root ("/" is home). */
  path: string;
  onPathChange: (path: string) => void;
}

/**
 * The real public template rendered from the editor's unsaved draft. Its
 * links move between preview pages instead of leaving the editor, and its
 * forms never send anything.
 */
export function WebsitePreview({ data, width, onWidthChange, path, onPathChange }: WebsitePreviewProps): ReactElement {
  const [notice, setNotice] = useState<string>();

  const onClickCapture = (event: MouseEvent<HTMLDivElement>) => {
    const anchor = (event.target as HTMLElement).closest('a');
    if (!anchor) return;
    event.preventDefault();
    event.stopPropagation();
    const href = anchor.getAttribute('href') ?? '';
    if (href === PREVIEW_ROOT || href.startsWith(`${PREVIEW_ROOT}/`)) {
      setNotice(undefined);
      onPathChange(href.slice(PREVIEW_ROOT.length) || '/');
    } else {
      setNotice('Links to other websites, email and phone open only on the published site.');
    }
  };

  return (
    <section aria-label="Website preview" className="min-w-0 space-y-3">
      <div className="flex flex-col gap-2">
        <div className="min-w-0">
          <h3 className="text-base font-bold text-neutral-950">Preview</h3>
          <p className="text-sm text-neutral-600">Shows your unsaved changes. Forms here don’t send anything.</p>
        </div>
        <Segmented<PreviewWidth>
          label="Preview width"
          hideLabel
          value={width}
          onChange={onWidthChange}
          options={[{ value: 'desktop', label: 'Computer' }, { value: 'phone', label: 'Phone width' }]}
        />
      </div>
      {notice && <p role="status" className="text-sm text-neutral-700">{notice}</p>}
      <div className="rounded-2xl border border-neutral-200 bg-neutral-100 p-2 sm:p-3">
        <div
          data-testid="website-preview-frame"
          onClickCapture={onClickCapture}
          onSubmitCapture={(event) => {
            event.preventDefault();
            event.stopPropagation();
            setNotice('Forms send only from the published site. Nothing was sent.');
          }}
          className={cn(
            'relative isolate mx-auto h-[32rem] max-h-[70vh] overflow-y-auto overflow-x-hidden rounded-xl bg-white shadow-sm',
            width === 'phone' ? 'max-w-[390px]' : 'max-w-full',
          )}
        >
          <PublicWebsite data={data} basePath={PREVIEW_ROOT} pathname={`${PREVIEW_ROOT}${path === '/' ? '' : path}`} preview />
        </div>
      </div>
    </section>
  );
}
