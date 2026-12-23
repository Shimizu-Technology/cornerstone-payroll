import { expect, it } from 'vitest';
import { embedUrl } from './media';

it('accepts only direct video URLs with no extra parameters', () => {
  for (const prefix of ['youtube.com/watch?v=', 'youtu.be/', 'www.youtube.com/embed/', 'youtube-nocookie.com/embed/']) {
    expect(embedUrl(`https://${prefix}abcDEF12_-3`)).toBe('https://www.youtube-nocookie.com/embed/abcDEF12_-3?rel=0');
  }
  for (const prefix of ['vimeo.com/', 'player.vimeo.com/video/']) {
    expect(embedUrl(`https://${prefix}123`)).toBe('https://player.vimeo.com/video/123?dnt=1');
  }
  for (const url of ['http://vimeo.com/1', 'https://vimeo.com/../1', 'https://youtu.be/123', 'https://vimeo.com/1?x=2',
    'https://vimeo.com.evil/1', 'javascript:x', 'data:x']) expect(embedUrl(url)).toBeUndefined();
});
