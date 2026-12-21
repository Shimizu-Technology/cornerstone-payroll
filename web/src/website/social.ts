import type { SocialLink } from './types';

export const platformNames: Record<string, string> = {
  facebook: 'Facebook', instagram: 'Instagram', youtube: 'YouTube', linkedin: 'LinkedIn',
  x: 'X', tiktok: 'TikTok', whatsapp: 'WhatsApp', google_maps: 'Google Maps',
};

export const socialHosts: Record<string, string[]> = {
  facebook: ['facebook.com', 'www.facebook.com', 'm.facebook.com'],
  instagram: ['instagram.com', 'www.instagram.com'],
  youtube: ['youtube.com', 'www.youtube.com'],
  linkedin: ['linkedin.com', 'www.linkedin.com'],
  x: ['x.com', 'www.x.com', 'twitter.com', 'www.twitter.com'],
  tiktok: ['tiktok.com', 'www.tiktok.com'],
  whatsapp: ['wa.me'],
  google_maps: ['maps.google.com', 'maps.app.goo.gl', 'www.google.com'],
};

export function validSocialLink({ url, platform, label }: SocialLink): boolean {
  const unsafe = /<\s*\/?\s*[a-z!?][^>]*>|<\s*script\b|javascript\s*:|vbscript\s*:|data\s*:\s*text\/html|\bon[a-z]{2,}\s*=/i;
  if (!Object.hasOwn(socialHosts, platform) || url.length > 500 || unsafe.test(url) || (label && (label.length > 80 || unsafe.test(label)))) return false;
  const match = /^https:\/\/([a-z0-9.]+)(\/[a-zA-Z0-9_./~@+%=-]*)?([?#][a-zA-Z0-9_./~@+%=&?#,:-]*)?$/.exec(url);
  if (!match || !socialHosts[platform].includes(match[1])) return false;
  const path = match[2] ?? '';
  if (/%(?![a-f0-9]{2})/i.test(url) || /%(?:2e|25|2f|5c)|(?:^|\/)\.{1,2}(?:\/|$)/i.test(path)) return false;
  if (match[1] === 'www.google.com') return /^\/maps(?:\/|$)/.test(path);
  if (match[1] === 'wa.me') return /^\/[1-9]\d{6,14}$/.test(path);
  return true;
}
