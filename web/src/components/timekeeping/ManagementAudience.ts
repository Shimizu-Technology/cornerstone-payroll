import { createContext } from 'react';

export type ManagementProps = { audience?: 'staff' | 'client' };

// Nested dialogs, live refreshes and PIN checks use the page's audience.
export const ManagementAudience = createContext<'staff' | 'client'>('staff');
