import { describe, expect, it } from 'vitest';
import { socialHosts, validSocialLink } from './social';

describe('Website social links', () => {
  it('checks platform, host, scheme and raw path before URL normalization', () => {
    for (const [platform, hosts] of Object.entries(socialHosts)) {
      for (const host of hosts) {
        const path = host === 'wa.me' ? '/16715550100' : '/maps/place/Studio';
        expect(validSocialLink({ platform, url: 'https://' + host + path })).toBe(true);
      }
    }
    for (const url of ['javascript:alert(1)', 'data:text/html,x', 'http://x.com', 'https://x.com.bad.test', 'https://user@x.com', 'https://x.com/../profile', 'https://x.com/%2e%2e/profile']) {
      expect(validSocialLink({ platform: 'x', url })).toBe(false);
    }
    expect(validSocialLink({ platform: 'whatsapp', url: 'https://wa.me/+12345678' })).toBe(false);
    expect(validSocialLink({ platform: 'google_maps', url: 'https://www.google.com/mapsother' })).toBe(false);
  });
});
