import { useContext } from 'react';
import { clientTimekeepingLocationRulesApi, timekeepingLocationRulesApi } from '@/services/timekeeping-location-rules';
import { ManagementAudience } from './ManagementAudience';

export function useLocationRulesApi() {
  return useContext(ManagementAudience) === 'client' ? clientTimekeepingLocationRulesApi : timekeepingLocationRulesApi;
}
