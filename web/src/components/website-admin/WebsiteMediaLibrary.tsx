import { createContext, useContext, useEffect, useMemo, useState, type ReactNode } from 'react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { websiteAdminApi as api, type WebsiteScope } from '@/services/website-admin';
import { MediaContext, PreviewLoader, useWebsiteMedia, type WebsiteMedia } from '@/website/media';

const Refresh = createContext<() => void>(() => {});

export function WebsiteMediaProvider({ scope, children }: { scope: WebsiteScope; children: ReactNode }) {
  const [media, setMedia] = useState<WebsiteMedia[]>([]);
  const [version, refresh] = useState(0);
  const [error, setError] = useState('');
  const [previews] = useState(() => new Map<number, Promise<string | undefined>>());
  const load = useMemo(() => (id: number) => {
    const cached = previews.get(id);
    if (cached) return cached;
    const request = api.content(scope, id).then(({ blob }) => URL.createObjectURL(blob)).catch(() => {
      previews.delete(id);
      setError('A preview could not be loaded. Refresh to try again.');
      return undefined;
    });
    previews.set(id, request);
    return request;
  }, [scope, previews]);
  useEffect(() => () => {
    previews.forEach((request) => { void request.then((src) => { if (src) URL.revokeObjectURL(src); }); });
    previews.clear();
  }, [previews]);
  useEffect(() => {
    let active = true;
    api.media(scope).then((result) => {
      if (active) setMedia(result.media);
    }).catch(() => { if (active) setError('The library could not be loaded. Refresh to try again.'); });
    return () => { active = false; };
  }, [scope, version]);
  return <Refresh.Provider value={() => refresh((n) => n + 1)}>
    {error && <p role="alert">{error}</p>}
    <PreviewLoader.Provider value={load}><MediaContext.Provider value={media}>{children}</MediaContext.Provider></PreviewLoader.Provider>
  </Refresh.Provider>;
}

export function MediaPicker({ label, value, kind = 'photo', disabled, onChange }: {
  label: string; value?: number; kind?: WebsiteMedia['kind']; disabled: boolean; onChange: (id?: number) => void;
}) {
  const media = useContext(MediaContext).filter((item) => item.kind === kind);
  return <Select label={label} value={String(value ?? '')} disabled={disabled}
    error={value && !media.some((item) => item.id === value) ? 'Choose an available file.' : undefined}
    options={[{ value: '', label: 'None' }, ...media.map((item) => ({ value: String(item.id), label: item.alt_text || item.original_filename || `File ${item.id}` }))]}
    onChange={(event) => onChange(Number(event.target.value) || undefined)} />;
}

type LibraryProps = { scope: WebsiteScope; readOnly: boolean };

function MediaForm({ item, scope, readOnly }: LibraryProps & { item?: WebsiteMedia }) {
  const refresh = useContext(Refresh);
  const preview = useWebsiteMedia(item?.id);
  const [kind, setKind] = useState(item?.kind ?? 'photo');
  const [alt, setAlt] = useState(item?.alt_text ?? '');
  const [caption, setCaption] = useState(item?.caption ?? '');
  const [error, setError] = useState('');
  const [success, setSuccess] = useState('');
  const [busy, setBusy] = useState(false);
  const photo = kind === 'photo';
  const locked = readOnly || busy;
  const invalid = photo && !alt.trim();
  async function run(action: () => Promise<unknown>) {
    setBusy(true);
    setError('');
    try {
      setSuccess('');
      await action();
      setSuccess(item ? 'Details saved.' : 'File uploaded.');
      refresh();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : 'Could not save this change.');
    } finally {
      setBusy(false);
    }
  }
  return <form className="min-w-0 space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5"
    onSubmit={(event) => {
      event.preventDefault();
      if (invalid) return;
      const form = event.currentTarget;
      const data = new FormData(form);
      data.set('kind', kind);
      data.set('alt_text', alt);
      data.set('caption', caption);
      void run(async () => {
        if (item) return api.updateMedia(scope, item.id, { alt_text: alt, caption });
        await api.uploadMedia(scope, data);
        form.reset();
        setAlt('');
        setCaption('');
      });
    }}>
    {item ? <>
      {photo ? <img src={preview?.src} alt={item.alt_text} className="aspect-[16/10] w-full rounded-xl object-cover" />
        : <video controls muted src={preview?.src} className="aspect-[16/10] w-full rounded-xl" />}
      <p className="wrap-anywhere text-sm font-semibold">{item.original_filename}</p>
    </> : <div className="grid gap-4 sm:grid-cols-2">
      <Select label="File type" value={kind} disabled={locked} onChange={(event) => setKind(event.target.value as WebsiteMedia['kind'])}
        options={[{ value: 'photo', label: 'Photo' }, { value: 'hero_video', label: 'Hero video loop' }]} />
      <Input key={kind} type="file" required name="file" label={photo ? 'JPEG, PNG or WebP up to 8 MB' : 'MP4 or WebM up to 6 MB'}
        accept={photo ? 'image/jpeg,image/png,image/webp' : 'video/mp4,video/webm'} disabled={locked} />
    </div>}
    <div className={item ? 'space-y-3' : 'grid gap-4 sm:grid-cols-2'}>
      <Input label={photo ? 'Alt text' : 'Video description (optional)'} value={alt} required={photo} maxLength={300}
        disabled={locked} onChange={(event) => setAlt(event.target.value)} error={invalid && alt ? 'Describe this photo.' : undefined} />
      <Input label="Caption (optional)" value={caption} maxLength={300} disabled={locked} onChange={(event) => setCaption(event.target.value)} />
    </div>
    {item && <p className="text-sm text-neutral-600">{item.refs.length ? `Used by ${item.refs.join(', ')}` : 'Unused'}</p>}
    {success && <p role="status" className="text-sm text-green-800">{success}</p>}
    {error && <p role="alert" className="text-sm text-red-700">{error}</p>}
    {!readOnly && <div className="flex flex-wrap gap-3">
      <Button type="submit" disabled={busy || invalid}>{item ? 'Save details' : 'Upload file'}</Button>
      {item && <Button type="button" variant="outline" disabled={busy || !!item.refs.length}
        onClick={() => { if (window.confirm('Delete this unused file?')) void run(() => api.deleteMedia(scope, item.id)); }}>Delete</Button>}
    </div>}
  </form>;
}

export function WebsiteMediaLibrary(props: LibraryProps) {
  const media = useContext(MediaContext);
  return <section className="space-y-5">
    <h2 className="text-xl font-bold">Media library</h2>
    <p className="text-sm text-neutral-600">{media.length} of 40 files · Up to four hero video loops (MP4 or WebM, 6 MB each)</p>
    {!props.readOnly && <MediaForm {...props} />}
    <div className="grid gap-5 md:grid-cols-2 xl:grid-cols-3">
      {media.map((item) => <MediaForm key={item.id} item={item} {...props} />)}
    </div>
  </section>;
}
