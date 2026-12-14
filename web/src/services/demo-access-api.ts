import api from './api';

export type DemoAccessCompany = { id: number; name: string; organization_name: string | null };

export type DemoAccessServerEntry = { email: string; has_login: boolean };

export type DemoAccessEntry = {
  id: number;
  email: string;
  source: 'admin_added' | 'client_invite' | 'supervisor_invite';
  added_at: string;
  added_by_name: string | null;
  has_login: boolean;
  /** Also in DEMO_EMAIL_ALLOWLIST, so removing it here changes nothing for this address. */
  also_on_server: boolean;
};

export type DemoAccessSummary = {
  company: { id: number; name: string };
  only_listed_addresses: boolean;
  switch_updated_at: string | null;
  /** How many addresses DEMO_EMAIL_ALLOWLIST holds; the addresses are listed for platform admins only. */
  server_entry_count: number;
  server_entries: DemoAccessServerEntry[];
  app_entries: DemoAccessEntry[];
};

const root = '/admin/demo_access';

export const demoAccessApi = {
  companies: () => api.get<{ data: { companies: DemoAccessCompany[] } }>(root),
  show: (companyId: number) => api.get<{ data: DemoAccessSummary }>(`${root}/${companyId}`),
  setOnlyListed: (companyId: number, value: boolean) =>
    api.patch<{ data: DemoAccessSummary }>(`${root}/${companyId}`, { only_listed_addresses: value }),
  addEmail: (companyId: number, email: string) =>
    api.post<{ data: DemoAccessSummary }>(`${root}/${companyId}/emails`, { email }),
  removeEmail: (companyId: number, id: number) =>
    api.delete<{ data: DemoAccessSummary }>(`${root}/${companyId}/emails/${id}`),
};
