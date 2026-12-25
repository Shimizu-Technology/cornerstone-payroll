# frozen_string_literal: true

require "rails_helper"

# p2.06 (#973): the Tax Documents Vault table is an isolated Tax table,
# proven under the real non-owner payroll_app role: invisible to every
# Payroll scope, pinned to one organization, return and client, with staff
# drafts and unscanned files invisible to a portal session in SQL, and scan
# state out of every runtime caller's reach.
RSpec.describe "Tax return documents database guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:staff_a) { create(:user, organization: org_a, company: nil, role: :tax_only) }
  let(:quarantine) { TaxDocumentStorage::QUARANTINE_PREFIX }
  let(:vault) { TaxDocumentStorage::VAULT_PREFIX }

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

  def key(prefix, tax_return, organization = tax_return.organization)
    TaxDocumentStorage.key_for(prefix, organization_id: organization.id, tax_return_id: tax_return.id, filename: "w2.pdf")
  end

  # A client and a return published to the portal (portal_visible), so a
  # portal session's view of its documents depends only on the document.
  def client_and_return!(organization, label)
    TenantScope.with_tax_staff(organization.id) do
      client = TaxClient.create!(organization: organization, first_name: label, last_name: "Sample")
      [ client, TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026, portal_visible: true) ]
    end
  end

  # A staff upload, then (like the scan job) its result in the Tax system scope.
  def document!(tax_return, visible:, status: "clean", deleted: false, uploader: nil)
    organization = tax_return.organization
    document = TenantScope.with_tax_staff(organization.id) do
      TaxReturnDocument.create!(organization: organization, tax_return: tax_return, tax_client_id: tax_return.tax_client_id,
        category: "w2", filename: "w2.pdf", content_type: "application/pdf", byte_size: 10, checksum_sha256: "a" * 64,
        client_visible: visible, scan_status: "pending", quarantine_key: key(quarantine, tax_return), uploaded_by: uploader)
    end
    TenantScope.as_tax_system(reason: "Settle a spec Tax document", actor: "spec") do
      settled = TaxReturnDocument.where(id: document.id)
      unless status == "pending"
        attributes = { scan_status: status, scanned_at: Time.current }
        attributes.merge!(storage_key: key(vault, tax_return), quarantine_key: nil) if status == "clean"
        settled.update_all(attributes)
      end
      settled.update_all(deleted_at: Time.current, client_visible: false) if deleted
    end
    document
  end

  def visible_ids
    connection.select_values("SELECT id FROM tax_return_documents ORDER BY id")
  end

  it "registers the table and its guards as isolated Tax objects, outside every Payroll set" do
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include("tax_return_documents")
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(28)
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
    expect(RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size).to eq(7)
    expect(RlsTables::PROTECTED_TABLES).not_to include("tax_return_documents")
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).not_to include("tax_return_documents")
    expect(RlsDatabase.table_status(connection).pluck("table")).not_to include("tax_return_documents")
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(11)
    status = RlsDatabase.isolated_table_status(connection).find { |row| row["table"] == "tax_return_documents" }
    expect(status).to include("installed" => true, "enabled" => true, "forced" => true, "policy" => true,
      "policies" => %w[tax_intake_insert:a:permissive tax_intake_select:r:permissive tax_isolation:*:restrictive
        tax_portal_insert:a:permissive tax_portal_select:r:permissive tax_staff:*:permissive tax_system:*:permissive])
    portal = connection.select_value("SELECT qual FROM pg_policies WHERE tablename = 'tax_return_documents' " \
      "AND policyname = 'tax_portal_select'")
    expect(portal).to include("client_visible = true", "scan_status", "'clean'", "upload_source", "'portal'",
      "deleted_at IS NULL", "app_try_tax_client_id()")
    insert = connection.select_value("SELECT with_check FROM pg_policies WHERE tablename = 'tax_return_documents' " \
      "AND policyname = 'tax_portal_insert'")
    expect(insert).to include("'pending'", "storage_key IS NULL", "portal_visible = true", "documents_enabled = true")
    expect(portal).to include("portal_visible = true")
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "passes every runtime verifier as payroll_app and shows a portal only its own clean, client-visible files" do
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
    expect(RlsDatabase.verify_runtime!(connection)).to be(true)
    expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

    client, tax_return = client_and_return!(org_a, "Alpha")
    _sibling, sibling_return = client_and_return!(org_a, "Sibling")
    _other, other_return = client_and_return!(org_b, "Bravo")
    published = document!(tax_return, visible: true, uploader: staff_a)
    draft = document!(tax_return, visible: false)
    unscanned = %w[pending not_scanned infected error].map { |status| document!(tax_return, visible: true, status: status) }
    deleted = document!(tax_return, visible: true, deleted: true)
    sibling = document!(sibling_return, visible: true)
    document!(other_return, visible: true)
    unpublished_return = TenantScope.with_tax_staff(org_a.id) do
      TaxReturn.create!(organization: org_a, tax_client: client, tax_year: 2025, portal_visible: false)
    end
    on_unpublished = document!(unpublished_return, visible: true)

    TenantScope.with_tax_staff(org_a.id) do
      expect(visible_ids).to contain_exactly(published.id, draft.id, *unscanned.map(&:id), deleted.id, sibling.id,
        on_unpublished.id)
    end
    TenantScope.with_tax_portal(org_a.id, client.id) do
      # The draft (client_visible false), every non-clean file, the deleted
      # file, a clean client_visible file on an unpublished return and
      # another client's file on its published return are invisible in SQL.
      expect(visible_ids).to eq([ published.id ])
      expect(connection.select_value("SELECT count(*) FROM tax_return_documents WHERE id = #{on_unpublished.id}")).to eq(0)
      expect(connection.select_value("SELECT count(*) FROM tax_return_documents WHERE id = #{sibling.id}")).to eq(0)
      expect(TaxReturnDocument.portal_visible.pluck(:id)).to eq([ published.id ])
      expect(connection.exec_update("UPDATE tax_return_documents SET client_visible = true")).to eq(0)
      refused(/row-level security/) do
        connection.execute("INSERT INTO tax_return_documents (organization_id, tax_client_id, tax_return_id, filename, " \
          "content_type, byte_size, checksum_sha256, quarantine_key, created_at, updated_at) VALUES (#{org_a.id}, #{client.id}, " \
          "#{tax_return.id}, 'x.pdf', 'application/pdf', 1, '#{'b' * 64}', '#{key(quarantine, tax_return)}', now(), now())")
      end
    end
    TenantScope.with_company(company_a.id) do
      expect(visible_ids).to be_empty
      expect(connection.exec_update("UPDATE tax_return_documents SET client_visible = true")).to eq(0)
    end
    TenantScope.as_system(reason: "Prove Payroll system mode can't see Tax documents") { expect(visible_ids).to be_empty }
    expect { TaxReturnDocument.count }.to raise_error(TenantScope::MissingContextError, /tax_return_documents/)
    TenantScope.as_tax_system(reason: "Count every organization's Tax documents", actor: "spec") do
      expect(visible_ids.size).to eq(10)
    end
  end

  # p3.03 (#984): a portal upload is a pending, client_visible portal row in
  # quarantine on a published return that takes documents, and the portal can
  # follow its own uploads' scan while downloads stay clean-only.
  it "lets a portal insert only pending portal uploads on a published return and list them in any scan state" do
    enforce_as_runtime_role!
    client, tax_return = client_and_return!(org_a, "Alpha")
    unpublished = TenantScope.with_tax_staff(org_a.id) { TaxReturn.create!(organization: org_a, tax_client: client, tax_year: 2025) }
    no_documents = TenantScope.with_tax_staff(org_a.id) do
      TaxReturn.create!(organization: org_a, tax_client: client, tax_year: 2024, portal_visible: true, documents_enabled: false)
    end
    TenantScope.with_tax_staff(org_a.id) { tax_return.update!(portal_visible: true) }
    insert = lambda do |target, **overrides|
      values = { organization_id: org_a.id, tax_client_id: target.tax_client_id, tax_return_id: target.id, filename: "'x.pdf'",
        content_type: "'application/pdf'", byte_size: 1, checksum_sha256: "'#{'b' * 64}'", quarantine_key: "'#{key(quarantine, target)}'",
        client_visible: true, upload_source: "'portal'", scan_status: "'pending'", created_at: "now()", updated_at: "now()" }
        .merge(overrides)
      connection.select_value("INSERT INTO tax_return_documents (#{values.keys.join(', ')}) VALUES (#{values.values.join(', ')}) " \
        "RETURNING id")
    end
    staff_pending = document!(tax_return, visible: true, status: "pending")

    TenantScope.with_tax_portal(org_a.id, client.id) do
      uploaded = insert.call(tax_return)
      expect(visible_ids).to eq([ uploaded ])
      expect(visible_ids).not_to include(staff_pending.id)
      {
        "a staff upload" => { upload_source: "'staff'" },
        "a hidden upload" => { client_visible: false },
        "an already-clean upload" => { scan_status: "'clean'" },
        "a vault key" => { storage_key: "'#{key(vault, tax_return)}'" }
      }.each_value do |overrides|
        refused(/row-level security|tax_return_document_guarded/) { insert.call(tax_return, **overrides) }
      end
      refused(/row-level security/) { insert.call(unpublished) }
      refused(/row-level security/) { insert.call(no_documents) }
    end
    uploaded_id = TenantScope.with_tax_staff(org_a.id) { TaxReturnDocument.find_by!(upload_source: "portal").id }
    TenantScope.as_tax_system(reason: "Settle a spec portal upload as infected", actor: "spec") do
      TaxReturnDocument.where(id: uploaded_id).update_all(scan_status: "infected", scanned_at: Time.current)
    end
    TenantScope.with_tax_portal(org_a.id, client.id) do
      expect(visible_ids).to eq([ uploaded_id ])
      expect(TaxReturnDocument.portal_visible.pluck(:id)).to be_empty
      expect(TaxReturnDocument.portal_listed.pluck(:id)).to eq([ uploaded_id ])
      expect(connection.exec_update("UPDATE tax_return_documents SET scan_status = 'clean'")).to eq(0)
    end
    # Unpublishing the return hides its documents from the portal in SQL too.
    TenantScope.with_tax_staff(org_a.id) { tax_return.update!(portal_visible: false) }
    TenantScope.with_tax_portal(org_a.id, client.id) { expect(visible_ids).to be_empty }
  end

  it "refuses cross-organization and cross-client links and organization moves, even in the Tax system scope" do
    enforce_as_runtime_role!
    _client_a, return_a = client_and_return!(org_a, "Alpha")
    client_a2, = client_and_return!(org_a, "Second")
    client_b, return_b = client_and_return!(org_b, "Bravo")
    document = document!(return_a, visible: false, status: "pending")
    insert = lambda do |client_id, return_id|
      connection.execute("INSERT INTO tax_return_documents (organization_id, tax_client_id, tax_return_id, filename, " \
        "content_type, byte_size, checksum_sha256, quarantine_key, created_at, updated_at) VALUES (#{org_a.id}, #{client_id}, " \
        "#{return_id}, 'x.pdf', 'application/pdf', 1, '#{'b' * 64}', '#{quarantine}org/#{org_a.id}/tax_returns/#{return_id}/x/y.pdf', " \
        "now(), now())")
    end

    TenantScope.as_tax_system(reason: "Prove composite tenant keys", actor: "spec") do
      refused(/fk_tax_return_documents_tax_client_tenant/) { insert.call(client_b.id, return_a.id) }
      refused(/fk_tax_return_documents_tax_return_tenant/) { insert.call(return_a.tax_client_id, return_b.id) }
      # A document can't claim a different client than its return's.
      refused(/fk_tax_return_documents_tax_return_client_tenant/) { insert.call(client_a2.id, return_a.id) }
      refused(/never move to another organization/) do
        connection.execute("UPDATE tax_return_documents SET organization_id = #{org_b.id} WHERE id = #{document.id}")
      end
      # Keys stay in their own organization's and return's namespace.
      refused(/tax_return_documents_quarantine_key_namespace/) do
        connection.execute("UPDATE tax_return_documents SET quarantine_key = '#{key(quarantine, return_b)}' WHERE id = #{document.id}")
      end
      refused(/tax_return_documents_quarantine_key_namespace/) do
        connection.execute("UPDATE tax_return_documents SET quarantine_key = '#{vault}org/#{org_a.id}/tax_returns/" \
          "#{return_a.id}/x/y.pdf' WHERE id = #{document.id}")
      end
      refused(/tax_return_documents_vault_only_clean/) do
        connection.execute("UPDATE tax_return_documents SET storage_key = '#{key(vault, return_a)}' WHERE id = #{document.id}")
      end
      refused(/tax_return_documents_clean_in_vault/) do
        connection.execute("UPDATE tax_return_documents SET scan_status = 'clean', scanned_at = now() WHERE id = #{document.id}")
      end
    end
    TenantScope.with_tax_staff(org_a.id) do
      refused(/fk_tax_return_documents_tax_return_client_tenant|tax_returns/) do
        connection.execute("UPDATE tax_returns SET tax_client_id = #{client_a2.id} WHERE id = #{return_a.id}")
      end
    end
  end

  it "keeps scan state and file identity out of the staff scope and never hard-deletes a document" do
    enforce_as_runtime_role!
    _client, tax_return = client_and_return!(org_a, "Alpha")
    pending = document!(tax_return, visible: false, status: "pending")
    clean = document!(tax_return, visible: false)
    insert = lambda do |columns, values|
      connection.execute("INSERT INTO tax_return_documents (organization_id, tax_client_id, tax_return_id, filename, " \
        "content_type, byte_size, checksum_sha256, quarantine_key, created_at, updated_at#{columns}) VALUES (#{org_a.id}, " \
        "#{tax_return.tax_client_id}, #{tax_return.id}, 'x.pdf', 'application/pdf', 1, '#{'b' * 64}', " \
        "'#{key(quarantine, tax_return)}', now(), now()#{values})")
    end

    TenantScope.with_tax_staff(org_a.id) do
      refused(/tax_return_document_guarded/, error: PG::InsufficientPrivilege) { insert.call(", scan_status", ", 'not_scanned'") }
      refused(/tax_return_document_guarded/) { insert.call(", legacy_uploaded_by_name", ", 'Former Employee'") }
      refused(/tax_return_document_guarded/) do
        connection.execute("UPDATE tax_return_documents SET scan_status = 'clean', scanned_at = now(), quarantine_key = NULL, " \
          "storage_key = '#{key(vault, tax_return)}' WHERE id = #{pending.id}")
      end
      refused(/tax_return_document_guarded/) do
        connection.execute("UPDATE tax_return_documents SET checksum_sha256 = '#{'c' * 64}' WHERE id = #{clean.id}")
      end
      refused(/tax_return_document_guarded/) do
        connection.execute("UPDATE tax_return_documents SET storage_key = '#{key(vault, tax_return)}' WHERE id = #{clean.id}")
      end
      refused(/tax_return_document_guarded: Tax documents are deleted by tombstone/) do
        connection.execute("DELETE FROM tax_return_documents WHERE id = #{clean.id}")
      end
      refused(/tax_return_documents_deleted_hidden/) do
        connection.execute("UPDATE tax_return_documents SET deleted_at = now(), client_visible = true WHERE id = #{clean.id}")
      end

      # What staff may do: show or hide, recategorize, delete, then clear the
      # deleted file's keys.
      expect(connection.exec_update("UPDATE tax_return_documents SET client_visible = true, category = 'final_return' " \
        "WHERE id = #{clean.id}")).to eq(1)
      expect(connection.exec_update("UPDATE tax_return_documents SET deleted_at = now(), deleted_by_id = #{staff_a.id}, " \
        "client_visible = false WHERE id = #{clean.id}")).to eq(1)
      expect(connection.exec_update("UPDATE tax_return_documents SET storage_key = NULL WHERE id = #{clean.id}")).to eq(1)
      refused(/tax_return_document_guarded: a deleted Tax document stays deleted/) do
        connection.execute("UPDATE tax_return_documents SET deleted_at = NULL, deleted_by_id = NULL WHERE id = #{clean.id}")
      end
    end
    TenantScope.as_tax_system(reason: "The scan job settles a result", actor: "spec") do
      expect(connection.exec_update("UPDATE tax_return_documents SET scan_status = 'infected', scanned_at = now(), " \
        "quarantine_key = NULL WHERE id = #{pending.id}")).to eq(1)
    end
  end
end
