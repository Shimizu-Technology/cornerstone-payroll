# frozen_string_literal: true

require "rails_helper"

# p2.56: tax_document_requests is an isolated Tax table, proven under the
# real non-owner payroll_app role. A portal session reads only its own
# client's requests on a published return, and may only answer a needed one
# with its own upload; another client, another firm, an archived client, a
# hidden return and a view-only link can't.
RSpec.describe "Tax document requests database guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:archiver) { create(:user, organization: org_a, company: nil, role: :tax_only) }
  let!(:portal_user) { create(:user, organization: org_a, company: nil, role: :tax_client) }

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

  def staff(organization = org_a, &)
    TenantScope.with_tax_staff(organization.id, &)
  end

  def return!(organization, label, client: nil, **attributes)
    staff(organization) do
      client ||= TaxClient.create!(organization: organization, first_name: label, last_name: "Sample")
      TaxReturn.create!({ organization: organization, tax_client: client, tax_year: 2026, portal_visible: true }.merge(attributes))
    end
  end

  def request!(tax_return, label: "1099-INT")
    staff(tax_return.organization) do
      TaxDocumentRequest.create!(organization_id: tax_return.organization_id, tax_client_id: tax_return.tax_client_id,
        tax_return: tax_return, label: label, asked_at: Time.current)
    end
  end

  def document!(tax_return, source: "portal", status: "pending", visible: true)
    key = TaxDocumentStorage.key_for(TaxDocumentStorage::QUARANTINE_PREFIX, organization_id: tax_return.organization_id,
      tax_return_id: tax_return.id, filename: "x.pdf")
    document = staff(tax_return.organization) do
      TaxReturnDocument.create!(organization_id: tax_return.organization_id, tax_return: tax_return, tax_client_id: tax_return.tax_client_id,
        filename: "x.pdf", content_type: "application/pdf", byte_size: 10, checksum_sha256: "a" * 64, client_visible: visible,
        scan_status: "pending", upload_source: source, quarantine_key: key)
    end
    unless status == "pending"
      TenantScope.as_tax_system(reason: "Settle a spec document", actor: "spec") do
        TaxReturnDocument.where(id: document.id).update_all(scan_status: status, scanned_at: Time.current)
      end
    end
    document
  end

  def link!(tax_return, basis: "self", relationship: "self", user: portal_user)
    staff(tax_return.organization) do
      TaxClientAccountLink.create!(organization_id: tax_return.organization_id, tax_client_id: tax_return.tax_client_id, user: user,
        relationship: relationship, authorization_basis: basis, status: "active", accepted_at: Time.current)
    end
  end

  def portal(tax_return, link, &)
    TenantScope.with_tax_portal(tax_return.organization_id, tax_return.tax_client_id, link_id: link&.id, &)
  end

  def visible_ids
    connection.select_values("SELECT id FROM tax_document_requests ORDER BY id")
  end

  def answer(request, document, set: "")
    connection.exec_update("UPDATE tax_document_requests SET status = 'received', received_at = now(), received_via = 'portal', " \
      "tax_return_document_id = #{document.id}#{set} WHERE id = #{request.id}")
  end

  it "registers the table and its guard as isolated Tax objects, one of 31 Tax tables, outside every Payroll set" do
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include("tax_document_requests")
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(31)
    expect(RlsTables::PROTECTED_TABLES).not_to include("tax_document_requests")
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(12)
    status = RlsDatabase.isolated_table_status(connection).find { |row| row["table"] == "tax_document_requests" }
    expect(status).to include("installed" => true, "enabled" => true, "forced" => true, "policy" => true,
      "policies" => %w[tax_isolation:*:restrictive tax_portal_select:r:permissive tax_portal_update:w:permissive
        tax_staff:*:permissive tax_system:*:permissive])
    # The policy names the same view-only bases the portal does.
    TaxPortal::LinkPermissions::VIEW_ONLY_AUTHORIZATION_BASES.each do |basis|
      expect(RlsTables::PORTAL_REQUEST_LINK).to include("'#{basis}'")
    end
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
  end

  it "shows a portal only its own client's requests on a published return" do
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
    mine = return!(org_a, "Alpha")
    hidden = return!(org_a, nil, client: staff { mine.tax_client }, tax_year: 2025, portal_visible: false)
    sibling = return!(org_a, "Sibling")
    foreign = return!(org_b, "Bravo")
    link = link!(mine)
    own = request!(mine)
    others = [ hidden, sibling, foreign ].map { |tax_return| request!(tax_return) }

    portal(mine, link) do
      expect(visible_ids).to eq([ own.id ])
      others.each { |request| expect(answer(request, document_stub(own))).to eq(0) }
    end
    staff { expect(visible_ids).to contain_exactly(own.id, others[0].id, others[1].id) }
    TenantScope.with_company(company_a.id) { expect(visible_ids).to be_empty }
    TenantScope.as_system(reason: "Prove Payroll system mode can't see document requests") { expect(visible_ids).to be_empty }
    expect { TaxDocumentRequest.count }.to raise_error(TenantScope::MissingContextError, /tax_document_requests/)

    # Unpublishing the return, or archiving the client, hides them at once.
    staff { mine.update!(portal_visible: false) }
    portal(mine, link) { expect(visible_ids).to be_empty }
    staff do
      mine.update!(portal_visible: true)
      mine.tax_client.update!(archived_at: Time.current, archived_by: archiver)
    end
    portal(mine, link) do
      expect(visible_ids).to be_empty
      expect(answer(own, document_stub(own))).to eq(0)
    end
  end

  # An ID for statements that must match no row at all.
  def document_stub(request)
    Struct.new(:id).new(request.id)
  end

  it "lets a portal only answer a needed request with its own upload, and a view-only link not even that" do
    enforce_as_runtime_role!
    mine = return!(org_a, "Alpha")
    other = return!(org_a, nil, client: staff { mine.tax_client }, tax_year: 2025)
    request = request!(mine)
    link = link!(mine)
    upload = document!(mine)
    viewer = link!(mine, basis: "form_8821", relationship: "authorized_representative",
      user: create_viewer)

    portal(mine, viewer) do
      expect(visible_ids).to eq([ request.id ])
      expect(answer(request, upload)).to eq(0)
      expect(TaxDocumentRequest.lock.find_by(id: request.id)).to be_nil
    end
    portal(mine, nil) { expect(answer(request, upload)).to eq(0) }

    staff_file = document!(mine, source: "staff")
    infected = document!(mine, status: "infected")
    elsewhere = document!(other)
    portal(mine, link) do
      guarded = /tax_document_request_guarded/
      [ staff_file, infected, elsewhere ].each { |file| refused(guarded, error: PG::InsufficientPrivilege) { answer(request, file) } }
      refused(guarded) { answer(request, upload, set: ", label = 'Something else'") }
      refused(guarded) { answer(request, upload, set: ", ask_round = 2") }
      refused(guarded) { connection.execute("UPDATE tax_document_requests SET status = 'cancelled', cancelled_at = now()") }
      refused(guarded) { connection.execute("UPDATE tax_document_requests SET note = 'mine'") }
      refused(/row-level security|tax_document_request_guarded/) do
        connection.execute("INSERT INTO tax_document_requests (organization_id, tax_client_id, tax_return_id, label, asked_at, " \
          "created_at, updated_at) VALUES (#{org_a.id}, #{mine.tax_client_id}, #{mine.id}, 'Mine', now(), now(), now())")
      end
      expect(connection.exec_delete("DELETE FROM tax_document_requests")).to eq(0)
      expect(answer(request, upload)).to eq(1)
      # Once it's in, only staff can ask again.
      refused(guarded) { connection.execute("UPDATE tax_document_requests SET status = 'needed', received_at = NULL, received_via = NULL, tax_return_document_id = NULL") }
    end

    # A return that stopped taking documents takes no answers either.
    staff { mine.update!(documents_enabled: false) }
    second = request!(mine, label: "Photo ID")
    portal(mine, link) do
      expect(visible_ids).to eq([ request.id, second.id ])
      expect(answer(second, upload)).to eq(0)
    end
  end

  def create_viewer
    TenantScope.as_system(reason: "Create a spec viewer") { create(:user, organization: org_a, company: nil, role: :tax_client) }
  end

  it "keeps a request on its own organization, return and client, with a file from the same return" do
    enforce_as_runtime_role!
    mine = return!(org_a, "Alpha")
    second = return!(org_a, "Second")
    foreign = return!(org_b, "Bravo")
    request = request!(mine)
    file = document!(second, source: "staff")
    foreign_file = document!(foreign, source: "staff")
    insert = lambda do |client_id, return_id|
      connection.execute("INSERT INTO tax_document_requests (organization_id, tax_client_id, tax_return_id, label, asked_at, created_at, " \
        "updated_at) VALUES (#{org_a.id}, #{client_id}, #{return_id}, 'W-2', now(), now(), now())")
    end

    TenantScope.as_tax_system(reason: "Prove composite tenant keys", actor: "spec") do
      refused(/fk_tax_document_requests_tax_client_tenant/) { insert.call(foreign.tax_client_id, mine.id) }
      refused(/fk_tax_document_requests_tax_return_tenant/) { insert.call(mine.tax_client_id, foreign.id) }
      refused(/fk_tax_document_requests_tax_return_client_tenant/) { insert.call(second.tax_client_id, mine.id) }
      refused(/never move to another organization/) do
        connection.execute("UPDATE tax_document_requests SET organization_id = #{org_b.id} WHERE id = #{request.id}")
      end
      [ file, foreign_file ].each do |wrong|
        refused(/fk_tax_document_requests_document_return_tenant/) { answer(request, wrong) }
      end
    end
    staff do
      refused(/tax_document_request_guarded/) do
        connection.execute("UPDATE tax_document_requests SET tax_return_id = #{second.id}, tax_client_id = #{second.tax_client_id} " \
          "WHERE id = #{request.id}")
      end
      refused(/tax_document_request_guarded: a document request is cancelled, never removed/) do
        connection.execute("DELETE FROM tax_document_requests WHERE id = #{request.id}")
      end
      refused(/tax_document_requests_received_check/) do
        connection.execute("UPDATE tax_document_requests SET status = 'received' WHERE id = #{request.id}")
      end
      refused(/tax_document_requests_received_via_check/) do
        connection.execute("UPDATE tax_document_requests SET status = 'received', received_at = now(), received_via = 'staff_file' " \
          "WHERE id = #{request.id}")
      end
      refused(/tax_document_requests_one_open_label|idx_tax_document_requests_one_open_label/) do
        connection.execute("INSERT INTO tax_document_requests (organization_id, tax_client_id, tax_return_id, label, asked_at, created_at, " \
          "updated_at) VALUES (#{org_a.id}, #{mine.tax_client_id}, #{mine.id}, ' 1099-int', now(), now(), now())")
      end
    end
  end
end
