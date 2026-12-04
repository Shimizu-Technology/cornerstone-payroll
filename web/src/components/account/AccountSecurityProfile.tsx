import { UserProfile } from '@clerk/react';

export function AccountSecurityProfile() {
  return (
    <UserProfile
      routing="hash"
      appearance={{
        elements: {
          rootBox: 'w-full max-w-full',
          // Clerk's fixed-height card normally scrolls its page pane. Let the app page scroll instead.
          cardBox: {
            className: 'w-full max-w-full shadow-none border border-neutral-200 rounded-2xl',
            height: 'auto',
          },
          scrollBox: { flex: '1 1 auto', minWidth: 0 },
          pageScrollBox: { height: 'auto', flex: '1 1 auto', overflow: 'visible' },
        },
      }}
    />
  );
}
