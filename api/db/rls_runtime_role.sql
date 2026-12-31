-- Lead only. Run with psql as the direct migration owner. Repeat the grants
-- below if existing tables are added by a different owner.
CREATE ROLE payroll_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS;
\password payroll_app
GRANT USAGE ON SCHEMA public TO payroll_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO payroll_app;
-- audit_logs is append-only for the runtime role (WISP addendum G-8).
REVOKE UPDATE, DELETE, TRUNCATE ON TABLE public.audit_logs FROM payroll_app;
-- tax_audit_logs is read-only for the runtime role; tax_audit_log_append is its only writer (#969).
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.tax_audit_logs FROM payroll_app;
-- website_audit_logs is read-only for the runtime role; website_audit_log_append is its only writer (#986).
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.website_audit_logs FROM payroll_app;
-- certified_payroll_rule_sets is read-only for the runtime role; new versions arrive by migration (CP-0.2).
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.certified_payroll_rule_sets FROM payroll_app;
-- guam_ccpwr_schedules is read-only for the runtime role; new schedules arrive by migration (CP-4.1).
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.guam_ccpwr_schedules FROM payroll_app;
-- tax_return_workflow_events is append-only for the runtime role: SELECT and INSERT only (#972).
REVOKE UPDATE, DELETE, TRUNCATE ON TABLE public.tax_return_workflow_events FROM payroll_app;
-- tax_return_consents are revoked, never deleted; payroll_app holds no DELETE (#974).
REVOKE DELETE ON TABLE public.tax_return_consents FROM payroll_app;
-- tax_client_account_links are revoked, never hard-deleted; payroll_app holds no DELETE (#983).
REVOKE DELETE ON TABLE public.tax_client_account_links FROM payroll_app;
-- tax_return_payments are removed with a reason, never deleted; payroll_app holds no DELETE (p2.57).
REVOKE DELETE ON TABLE public.tax_return_payments FROM payroll_app;
-- tax_portal_share_requests are closed, never deleted; payroll_app holds no DELETE (p2.57).
REVOKE DELETE ON TABLE public.tax_portal_share_requests FROM payroll_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO payroll_app;
-- The only cross-company read the runtime role gets: a decision, never rows.
GRANT EXECUTE ON FUNCTION payroll_employee_login_link_decision(bigint, bigint, bigint[]) TO payroll_app;
-- Settings → Demo access: whether one demo company lists one address (a boolean, never rows).
GRANT EXECUTE ON FUNCTION payroll_demo_email_approved(bigint, text) TO payroll_app;
-- Demo organizations: whether one demo organization lists one address (a boolean, never rows).
GRANT EXECUTE ON FUNCTION payroll_demo_organization_email_approved(bigint, text) TO payroll_app;
-- Narrowly scoped organization-transfer rehome (atomically moves companies.organization_id,
-- rehomes only organization_id on that company's audit_logs, and appends audit_logs#rehomed).
GRANT EXECUTE ON FUNCTION rehome_company_audit_logs(bigint, bigint, bigint) TO payroll_app;
-- Tax Practice and Website organization scopes read an organization's open switches,
-- entitlements and custom domain limit only through this resolver (#968). The
-- app_try_* policy helpers keep PostgreSQL's default PUBLIC EXECUTE.
GRANT EXECUTE ON FUNCTION organization_module_runtime_state(bigint) TO payroll_app;
-- Append-only Tax audit writer; it refuses another scope's organization and
-- runtime-supplied timestamps or legacy ids outside the Tax system scope (#969).
GRANT EXECUTE ON FUNCTION tax_audit_log_append(bigint, text, text, text, text, bigint, text, integer, text, text, bigint, text, text, text, text, jsonb, timestamptz, text, text, text) TO payroll_app;
-- Tax Practice requests read one active Tax staff grant through this lookup, uncached,
-- before entering the Tax staff scope (#970).
GRANT EXECUTE ON FUNCTION tax_staff_grant_lookup(bigint, bigint) TO payroll_app;
-- Public intake matches a submission to an existing tax client by email, receiving
-- only the client id (#971).
GRANT EXECUTE ON FUNCTION tax_intake_match_email_digest(bigint, text) TO payroll_app;
-- OrganizationCompanyTransfer asks only whether a company has tax client or Website
-- links, never which (#971, #986).
GRANT EXECUTE ON FUNCTION company_has_tax_or_website_links(bigint) TO payroll_app;
-- OrganizationModuleSwitchService reads only the five non-PII hosting region policy
-- columns of tax_practice_settings across the Payroll/Tax scope boundary (p4.01).
GRANT EXECUTE ON FUNCTION tax_practice_region_policy_lookup(bigint) TO payroll_app;
-- Tax Client Portal workspace switcher, origin checks, and portal bootstrap read
-- cross-org active link metadata (zero taxpayer PII) through this lookup (#983).
GRANT EXECUTE ON FUNCTION tax_portal_links_for_user(bigint) TO payroll_app;
-- Tax Client Portal invite redemption looks up a single unexpired, unredeemed invite
-- by SHA-256 token digest before binding (#983).
GRANT EXECUTE ON FUNCTION tax_portal_invite_by_digest(text) TO payroll_app;
-- Append-only Website audit writer; scoped to Website scopes or pre-scope denials (#986).
GRANT EXECUTE ON FUNCTION website_audit_log_append(bigint, text, text, text, text, bigint, bigint, text, text, text, text, text, jsonb) TO payroll_app;
-- Read-only Website hostname resolver for verified custom domains and published platform site hosts (#986).
GRANT EXECUTE ON FUNCTION tenant_domain_resolve(text) TO payroll_app;
-- The public legacy Tax URL redirector reads only an organization's routing fields and
-- one legacy-to-native ID, through the site's verified or published host (p4.06).
GRANT EXECUTE ON FUNCTION legacy_tax_redirect_lookup(text, text, bigint) TO payroll_app;
-- How to pay on the portal's "Your bill" (p2.57): the acting link's own firm's payment
-- instructions and nothing else, since the portal reads no tax_practice_settings row.
GRANT EXECUTE ON FUNCTION tax_portal_payment_instructions() TO payroll_app;
-- Certified payroll retention hold on stored files (CP-1.8a): answers only whether a key is a
-- retained record still inside its retention period, across companies, so a delete can be refused.
GRANT EXECUTE ON FUNCTION certified_payroll_storage_key_held(text) TO payroll_app;
-- companies_organization_move_guard refuses payroll_app's direct companies.organization_id
-- changes, so this function is its only way to move a company (#950). No DELETE either, so a
-- company can't be deleted and re-inserted under another organization; no runtime path deletes one.
REVOKE DELETE ON TABLE public.companies FROM payroll_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO payroll_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO payroll_app;
