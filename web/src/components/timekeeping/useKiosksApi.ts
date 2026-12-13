import { useContext } from 'react';
import { clientTimekeepingKiosksApi, timekeepingKiosksApi } from '@/services/timekeeping-kiosks';
import { ManagementAudience } from './ManagementAudience';

export function useKiosksApi() {
  return useContext(ManagementAudience) === 'client' ? clientTimekeepingKiosksApi : timekeepingKiosksApi;
}
