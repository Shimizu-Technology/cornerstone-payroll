import { createContext, useContext, useEffect, useState } from 'react';

export interface WebsiteMedia {
  id: number;
  kind: 'photo' | 'hero_video';
  alt_text?: string;
  caption?: string;
  original_filename?: string;
  refs: string[];
  src?: string;
}

export const MediaContext = createContext<WebsiteMedia[]>([]);

// Only the editor supplies an authenticated loader. Public sites use bundled paths.
export const PreviewLoader = createContext<((id: number) => Promise<string | undefined>) | null>(null);

export function useWebsiteMedia(id?: number) {
  const item = useContext(MediaContext).find((asset) => asset.id === id);
  const load = useContext(PreviewLoader);
  const [preview, setPreview] = useState<{ id: number; src: string }>();
  useEffect(() => {
    if (!id || !item || !load) return;
    let active = true;
    void load(id).then((src) => { if (active && src) setPreview({ id, src }); });
    return () => { active = false; };
  }, [id, item, load]);
  return item && { ...item, src: item.src ?? (preview?.id === id ? preview?.src : undefined) };
}

export function embedUrl(value: string): string | undefined {
  const youtube = /^https:\/\/(?:(?:www\.)?youtube\.com\/(?:watch\?v=|embed\/)|youtu\.be\/|(?:www\.)?youtube-nocookie\.com\/embed\/)([A-Za-z0-9_-]{11})$/.exec(value);
  if (youtube) return `https://www.youtube-nocookie.com/embed/${youtube[1]}?rel=0`;
  const vimeo = /^https:\/\/(?:(?:www\.)?vimeo\.com\/|player\.vimeo\.com\/video\/)([0-9]{1,20})$/.exec(value);
  if (vimeo) return `https://player.vimeo.com/video/${vimeo[1]}?dnt=1`;
}
