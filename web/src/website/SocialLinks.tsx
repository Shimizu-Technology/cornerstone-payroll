import { ExternalLink } from 'lucide-react';
import { platformNames, validSocialLink } from './social';
import type { SocialLink } from './types';

export function SocialLinks({ links }: { links?: SocialLink[] }) {
  if (!links?.length) return null;
  return <div className="my-4 flex flex-wrap gap-4">
    {links.filter(validSocialLink).map((link, i) => (
      <a key={i} href={link.url} target="_blank" rel="noopener noreferrer" className="inline-flex min-w-0 items-center gap-1.5 font-medium [overflow-wrap:anywhere] hover:underline">
        <ExternalLink aria-hidden="true" size={16} />{link.label?.trim() ? link.label : platformNames[link.platform]}
      </a>
    ))}
  </div>;
}
