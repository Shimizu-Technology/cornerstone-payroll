import { UserProfile } from '@clerk/react';

export function AccountSecurityProfile() {
  return (
    <UserProfile
      routing="hash"
      appearance={{
        elements: {
          rootBox: { width: '100%', minWidth: 0 },
          // Clerk's fixed-height card normally scrolls its page pane. Let the app page scroll instead.
          cardBox: {
            width: '100%',
            maxWidth: '100%',
            minWidth: 0,
            height: 'auto',
            borderWidth: '1px',
            borderRadius: '1rem',
            boxShadow: 'none',
          },
          scrollBox: { flex: '1 1 auto', minWidth: 0, margin: 0 },
          pageScrollBox: {
            height: 'auto',
            flex: '1 1 auto',
            overflow: 'visible',
            scrollbarGutter: 'auto',
          },
        },
      }}
    />
  );
}
