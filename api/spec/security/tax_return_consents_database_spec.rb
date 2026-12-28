# frozen_string_literal: true

require "rails_helper"

# p2.07 (#974): the IRS §7216 consent table is an isolated Tax table, proven
# under the real non-owner payroll_app role: invisible to every Payroll scope,
# pinned to one organization, client, return and signed document, one kind
# per record, terms immutable, revocation once and never undone, never
# deleted, and a Payroll company link only for a business client holding an
# active payroll_entity_link Use consent.
RSpec.describe "Tax return consents database guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:staff_a) { create(:user, organization: org_a, company: nil, role: :tax_only) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def refused(pattern, error: nil)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern) do |raised|
      expect(raised.cause).to be_a(error) if error
    end
  end

  def client_and_return!(organization, label, client_type: "business")
    TenantScope.with_tax_staff(organization.id) do
      attributes = client_type == "business" ? { business_name: "#{label} Holdings" } : { first_name: label, last_name: "Sample" }
      client = TaxClient.create!(organization: organization, client_type: client_type, **attributes)
      [ client, TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026) ]
    end
  end

  # A staff upload settled (like the scan job) in the Tax system scope.
  def document!(tax_return, status: "clean")
    organization = tax_return.organization
    key = ->(prefix) { TaxDocumentStorage.key_for(prefix, organization_id: organization.id, tax_return_id: tax_return.id, filename: "c.pdf") }
    document = TenantScope.with_tax_staff(organization.id) do
      TaxReturnDocument.create!(organization: organization, tax_return: tax_return, tax_client_id: tax_return.tax_client_id,
        category: "other", filename: "consent.pdf", content_type: "application/pdf", byte_size: 10, checksum_sha256: "a" * 64,
        scan_status: "pending", quarantine_key: key.call(TaxDocumentStorage::QUARANTINE_PREFIX))
    end
    if status == "clean"
      TenantScope.as_tax_system(reason: "Settle a spec consent document", actor: "spec") do
        TaxReturnDocument.where(id: document.id).update_all(scan_status: "clean", scanned_at: Time.current,
          storage_key: key.call(TaxDocumentStorage::VAULT_PREFIX), quarantine_key: nil)
      end
    end
    document
  end

  def insert_sql(organization, client, evidence_id, **overrides)
    values = {
      organization_id: organization.id, tax_client_id: client.id, consent_kind: "'use'", purpose_key: "'payroll_entity_link'",
      disclosure_version: "'2026.1'", disclosure_text_sha256: "'#{'d' * 64}'", signature_method: "'staff_offline'",
      signer_name: "'Signer Sample'", signature_evidence_document_id: evidence_id || "NULL", granted_at: "now()",
      expires_at: "now() + interval '1 year'", copy_delivered_at: "now()", copy_delivery_channel: "'email'",
      created_at: "now()", updated_at: "now()"
    }.merge(overrides)
    "INSERT INTO tax_return_consents (#{values.keys.join(', ')}) VALUES (#{values.values.join(', ')}) RETURNING id"
  end

  def consent_ids
    connection.select_values("SELECT id FROM tax_return_consents ORDER BY id")
  end

  it "registers the table and its guards as isolated Tax objects, outside every Payroll set" do
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include("tax_return_consents")
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(28)
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
    expect(RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size).to eq(7)
    expect(RlsTables::PROTECTED_TABLES).not_to include("tax_return_consents")
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).not_to include("tax_return_consents")
    expect(RlsDatabase.table_status(connection).pluck("table")).not_to include("tax_return_consents")
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(11)
    status = RlsDatabase.isolated_table_status(connection).find { |row| row["table"] == "tax_return_consents" }
    # A portal session reads, e-signs and revokes its own client's consents (p3.04, #985).
    expect(status).to include("installed" => true, "enabled" => true, "forced" => true, "policy" => true,
      "policies" => %w[tax_isolation:*:restrictive tax_portal_insert:a:permissive tax_portal_select:r:permissive
        tax_portal_update:w:permissive tax_staff:*:permissive tax_system:*:permissive])
    foreign_keys = connection.select_values("SELECT conname FROM pg_constraint " \
      "WHERE conrelid = 'tax_return_consents'::regclass AND contype = 'f'")
    expect(foreign_keys).to include("fk_tax_return_consents_tax_client_tenant", "fk_tax_return_consents_tax_return_tenant",
      "fk_tax_return_consents_tax_return_client_tenant", "fk_tax_return_consents_evidence_document_client_tenant")
    TaxReturnConsentGuards::FUNCTION_NAMES.each do |name|
      expect(connection.select_value("SELECT prosecdef FROM pg_proc WHERE proname = #{connection.quote(name)}")).to be(false)
    end
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "passes every runtime verifier as payroll_app and hides consents from every Payroll scope" do
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
    expect(RlsDatabase.verify_runtime!(connection)).to be(true)
    expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

    client_a, return_a = client_and_return!(org_a, "Alpha")
    client_b, return_b = client_and_return!(org_b, "Bravo")
    evidence_a = document!(return_a)
    evidence_b = document!(return_b)
    own = TenantScope.with_tax_staff(org_a.id) { connection.select_value(insert_sql(org_a, client_a, evidence_a.id)) }
    TenantScope.with_tax_staff(org_b.id) { connection.select_value(insert_sql(org_b, client_b, evidence_b.id)) }

    TenantScope.with_tax_staff(org_a.id) { expect(consent_ids).to eq([ own ]) }
    TenantScope.with_company(company_a.id) do
      expect(consent_ids).to be_empty
      expect(connection.exec_update("UPDATE tax_return_consents SET revoked_at = now()")).to eq(0)
    end
    TenantScope.as_system(reason: "Prove Payroll system mode can't see Tax consents") { expect(consent_ids).to be_empty }
    expect { TaxReturnConsent.count }.to raise_error(TenantScope::MissingContextError, /tax_return_consents/)
    TenantScope.as_tax_system(reason: "Count every organization's Tax consents", actor: "spec") do
      expect(consent_ids.size).to eq(2)
    end
  end

  it "refuses combined, mismatched or unsigned consents and cross-client signed documents" do
    enforce_as_runtime_role!
    client, tax_return = client_and_return!(org_a, "Alpha")
    _other_client, other_return = client_and_return!(org_a, "Other")
    client_b, = client_and_return!(org_b, "Bravo")
    evidence = document!(tax_return)
    pending = document!(tax_return, status: "pending")
    other_evidence = document!(other_return)

    TenantScope.with_tax_staff(org_a.id) do
      refused(/tax_return_consents_consent_kind_check/) do
        connection.execute(insert_sql(org_a, client, evidence.id, consent_kind: "'use_and_disclosure'"))
      end
      refused(/tax_return_consents_purpose_kind_check/) do
        connection.execute(insert_sql(org_a, client, evidence.id, purpose_key: "'third_party_disclosure'"))
      end
      refused(/tax_return_consents_recipient_check/) do
        connection.execute(insert_sql(org_a, client, evidence.id, recipient_name: "'Recipient LLC'"))
      end
      refused(/tax_return_consents_recipient_check/) do
        connection.execute(insert_sql(org_a, client, evidence.id, consent_kind: "'disclosure'", purpose_key: "'third_party_disclosure'"))
      end
      refused(/tax_return_consents_offline_evidence_check/) { connection.execute(insert_sql(org_a, client, nil)) }
      refused(/tax_return_consents_payroll_link_client_wide/) do
        connection.execute(insert_sql(org_a, client, evidence.id, tax_year: 2026))
      end
      refused(/tax_return_consents_expiry_check/) do
        connection.execute(insert_sql(org_a, client, evidence.id, expires_at: "now() - interval '1 day'"))
      end
      refused(/tax_return_consent_guarded: the signed document must be a clean/, error: PG::CheckViolation) do
        connection.execute(insert_sql(org_a, client, pending.id))
      end
      # Another client's file: the guard refuses it before the composite key would.
      refused(/tax_return_consent_guarded: the signed document must be a clean/) do
        connection.execute(insert_sql(org_a, client, other_evidence.id))
      end
      refused(/tax_return_consent_guarded: only the taxpayer portal/, error: PG::InsufficientPrivilege) do
        connection.execute(insert_sql(org_a, client, nil, signature_method: "'portal_esign'", signer_user_id: staff_a.id,
          signer_ip_hash: "'#{'e' * 64}'", signer_user_agent: "'Spec'"))
      end
      refused(/tax_return_consent_guarded: a consent is recorded unrevoked/) do
        connection.execute(insert_sql(org_a, client, evidence.id, revoked_at: "now()"))
      end
      refused(/tax_return_consent_guarded: a consent cannot be signed in the future/) do
        connection.execute(insert_sql(org_a, client, evidence.id, granted_at: "now() + interval '1 day'",
          expires_at: "now() + interval '2 years'"))
      end
      expect(connection.select_value(insert_sql(org_a, client, evidence.id, consent_kind: "'disclosure'",
        purpose_key: "'third_party_disclosure'", recipient_name: "'Recipient LLC'", tax_return_id: tax_return.id))).to be_present
    end
    # An e-signed row (no vault file) in the Tax system scope reaches the
    # composite keys.
    esign = { signature_method: "'portal_esign'", signer_user_id: staff_a.id, signer_ip_hash: "'#{'e' * 64}'",
              signer_user_agent: "'Spec'" }
    TenantScope.as_tax_system(reason: "Prove composite tenant keys", actor: "spec") do
      refused(/fk_tax_return_consents_tax_client_tenant/) { connection.execute(insert_sql(org_a, client_b, nil, **esign)) }
      refused(/fk_tax_return_consents_tax_return_client_tenant/) do
        connection.execute(insert_sql(org_a, client, nil, consent_kind: "'disclosure'", purpose_key: "'third_party_disclosure'",
          recipient_name: "'Recipient LLC'", tax_return_id: other_return.id, **esign))
      end
      refused(/tax_return_consent_guarded: the signed document must be a clean/) do
        connection.execute(insert_sql(org_b, client_b, evidence.id))
      end
    end
  end

  it "keeps a consent's terms immutable, revokes once, never un-revokes and never deletes, even as the Tax system" do
    enforce_as_runtime_role!
    client, tax_return = client_and_return!(org_a, "Alpha")
    evidence = document!(tax_return)
    id = TenantScope.with_tax_staff(org_a.id) { connection.select_value(insert_sql(org_a, client, evidence.id)) }
    terms = [ "expires_at = now() + interval '5 years'", "purpose_key = 'advisory_cross_service'", "signer_name = 'Someone Else'",
      "disclosure_text_sha256 = '#{'f' * 64}'", "granted_at = now() - interval '1 day'", "copy_delivered_at = now() + interval '1 day'" ]

    TenantScope.with_tax_staff(org_a.id) do
      terms.each do |change|
        refused(/tax_return_consent_guarded: a consent's terms never change/) do
          connection.execute("UPDATE tax_return_consents SET #{change} WHERE id = #{id}")
        end
      end
      refused(/never move to another organization|tax_return_consent_guarded/) do
        connection.execute("UPDATE tax_return_consents SET organization_id = #{org_b.id} WHERE id = #{id}")
      end
      refused(/permission denied for table tax_return_consents/, error: PG::InsufficientPrivilege) do
        connection.execute("DELETE FROM tax_return_consents WHERE id = #{id}")
      end
      expect(connection.exec_update("UPDATE tax_return_consents SET revoked_at = now(), revoked_by_id = #{staff_a.id}, " \
        "revocation_reason = 'Taxpayer request' WHERE id = #{id}")).to eq(1)
      refused(/tax_return_consent_guarded: a revoked consent stays revoked/) do
        connection.execute("UPDATE tax_return_consents SET revoked_at = NULL, revoked_by_id = NULL, revocation_reason = NULL WHERE id = #{id}")
      end
      refused(/tax_return_consent_guarded: a revoked consent stays revoked/) do
        connection.execute("UPDATE tax_return_consents SET revocation_reason = 'Changed' WHERE id = #{id}")
      end
    end
    TenantScope.as_tax_system(reason: "Prove the Tax system can't rewrite a consent", actor: "spec") do
      refused(/tax_return_consent_guarded: a consent's terms never change/) do
        connection.execute("UPDATE tax_return_consents SET expires_at = now() + interval '9 years' WHERE id = #{id}")
      end
      refused(/tax_return_consent_guarded: a revoked consent stays revoked/) do
        connection.execute("UPDATE tax_return_consents SET revoked_at = NULL, revoked_by_id = NULL, revocation_reason = NULL WHERE id = #{id}")
      end
      refused(/permission denied for table tax_return_consents/, error: PG::InsufficientPrivilege) do
        connection.execute("DELETE FROM tax_return_consents WHERE id = #{id}")
      end
    end
    # Without the privilege (payroll_app has none), the trigger still refuses.
    expect(connection.select_value("SELECT has_table_privilege('payroll_app', 'tax_return_consents', 'DELETE')")).to be(false)
    connection.execute("RESET ROLE")
    TenantScope.as_tax_system(reason: "Prove the owner can't delete a consent", actor: "spec") do
      refused(/tax_return_consent_guarded: §7216 consents are revoked, never deleted/) do
        connection.execute("DELETE FROM tax_return_consents WHERE id = #{id}")
      end
    end
  end

  it "lets one signed document back consents of one kind only, in every scope" do
    enforce_as_runtime_role!
    client, tax_return = client_and_return!(org_a, "Alpha")
    evidence = document!(tax_return)
    other_evidence = document!(tax_return)
    disclosure = { consent_kind: "'disclosure'", purpose_key: "'third_party_disclosure'", recipient_name: "'Recipient LLC'" }

    TenantScope.with_tax_staff(org_a.id) do
      connection.execute(insert_sql(org_a, client, evidence.id))
      connection.execute(insert_sql(org_a, client, evidence.id, purpose_key: "'advisory_cross_service'"))
      refused(/tax_consent_evidence_kind_conflict: one signed document backs Use or Disclosure consents, never both/,
        error: PG::CheckViolation) do
        connection.execute(insert_sql(org_a, client, evidence.id, **disclosure))
      end
      connection.execute(insert_sql(org_a, client, other_evidence.id, **disclosure))
      refused(/tax_consent_evidence_kind_conflict/) { connection.execute(insert_sql(org_a, client, other_evidence.id)) }
    end
    TenantScope.as_tax_system(reason: "Prove the Tax system can't reuse a signed document across kinds", actor: "spec") do
      refused(/tax_consent_evidence_kind_conflict/) { connection.execute(insert_sql(org_a, client, evidence.id, **disclosure)) }
    end
    TenantScope.with_tax_staff(org_a.id) do
      expect(connection.select_rows("SELECT signature_evidence_document_id, consent_kind FROM tax_return_consents ORDER BY id"))
        .to eq([ [ evidence.id, "use" ], [ evidence.id, "use" ], [ other_evidence.id, "disclosure" ] ])
    end
  end

  it "links only a business client holding an active payroll_entity_link Use consent and keeps the signed document" do
    enforce_as_runtime_role!
    client, tax_return = client_and_return!(org_a, "Alpha")
    person, = client_and_return!(org_a, "Person", client_type: "individual")
    evidence = document!(tax_return)
    link = ->(target) { connection.execute("UPDATE tax_clients SET linked_company_id = #{company_a.id} WHERE id = #{target.id}") }

    TenantScope.with_tax_staff(org_a.id) do
      refused(/tax_payroll_link_requires_consent: an active payroll_entity_link Use consent/, error: PG::InsufficientPrivilege) do
        link.call(client)
      end
      refused(/tax_payroll_link_requires_consent: only a business tax client/) { link.call(person) }
      refused(/tax_payroll_link_requires_consent/) do
        connection.execute("INSERT INTO tax_clients (organization_id, client_type, business_name, linked_company_id, created_at, " \
          "updated_at) VALUES (#{org_a.id}, 'business', 'New Co', #{company_a.id}, now(), now())")
      end
      # An expired consent doesn't count.
      connection.execute(insert_sql(org_a, client, evidence.id, granted_at: "now() - interval '2 years'",
        expires_at: "now() - interval '1 year'", copy_delivered_at: "now() - interval '2 years'"))
      refused(/tax_payroll_link_requires_consent: an active/) { link.call(client) }

      id = connection.select_value(insert_sql(org_a, client, evidence.id))
      expect(link.call(client).cmd_tuples).to eq(1)
      refused(/tax_payroll_link_requires_consent: only a business tax client/) do
        connection.execute("UPDATE tax_clients SET client_type = 'individual', first_name = 'A', last_name = 'B' WHERE id = #{client.id}")
      end
      refused(/tax_consent_evidence_kept/, error: PG::InsufficientPrivilege) do
        connection.execute("UPDATE tax_return_documents SET deleted_at = now(), client_visible = false WHERE id = #{evidence.id}")
      end

      # A revoked consent no longer allows relinking, but unlinking always works.
      connection.execute("UPDATE tax_return_consents SET revoked_at = now() WHERE id = #{id}")
      connection.execute("UPDATE tax_clients SET linked_company_id = NULL WHERE id = #{client.id}")
      refused(/tax_payroll_link_requires_consent: an active/) { link.call(client) }
    end
    # Even the Tax system scope, which needs no consent, links only a business client.
    TenantScope.as_tax_system(reason: "Prove an individual never links", actor: "spec") do
      refused(/tax_payroll_link_requires_consent: only a business tax client/, error: PG::CheckViolation) { link.call(person) }
      expect(link.call(client).cmd_tuples).to eq(1)
      refused(/tax_payroll_link_requires_consent: only a business tax client/) do
        connection.execute("UPDATE tax_clients SET client_type = 'individual', first_name = 'A', last_name = 'B' WHERE id = #{client.id}")
      end
    end
  end
end
