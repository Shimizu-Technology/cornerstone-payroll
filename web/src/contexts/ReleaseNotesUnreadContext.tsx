import { type ReactElement, type ReactNode } from 'react';
import {
  ReleaseNotesUnreadContext,
  useReleaseNotesUnreadSource,
} from '@/hooks/useReleaseNotesUnread';

export function ReleaseNotesUnreadProvider({ children }: { children: ReactNode }): ReactElement {
  const value = useReleaseNotesUnreadSource(true);
  return (
    <ReleaseNotesUnreadContext.Provider value={value}>
      {children}
    </ReleaseNotesUnreadContext.Provider>
  );
}
