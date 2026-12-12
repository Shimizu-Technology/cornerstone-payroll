# frozen_string_literal: true

require "rails_helper"

# p4.02 (#994) R1: legacy_source_id is the Phase 4 import's key, so on the
# three tables whose runtime writes are guarded only the audited Tax system
# scope may set it, and nobody may change it. Proven under payroll_app, so an
# anonymous intake session or a staff member can't squat an import key or
# unlock TaxReturnWorkflowEvent::LEGACY_EVENT_TYPES.
RSpec.describe "Legacy source ID guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization) { create(:organization) }
  let(:quarantine) { TaxDocumentStorage::QUARANTINE_PREFIX }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def refused(pattern)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  def tax_system(&)
    TenantScope.as_tax_system(reason: "Prove the legacy source ID guards", actor: "spec", &)
  end

  def submission_attributes(id, **extra)
    { id: id, organization: organization, submitted_at: Time.current, payload: { "first_name" => "Sample" },
      upload_token_digest: SecureRandom.hex(32), upload_token_expires_at: 1.day.from_now, **extra }
  end

  def document_sql(tax_return, legacy_source_id: nil)
    key = "#{quarantine}org/#{organization.id}/tax_returns/#{tax_return.id}/#{SecureRandom.uuid}/x.pdf"
    "INSERT INTO tax_return_documents (organization_id, tax_client_id, tax_return_id, filename, content_type, byte_size, " \
      "checksum_sha256, quarantine_key, upload_source, client_visible, legacy_source_id, created_at, updated_at) VALUES " \
      "(#{organization.id}, #{tax_return.tax_client_id}, #{tax_return.id}, 'x.pdf', 'application/pdf', 1, '#{'c' * 64}', " \
      "'#{key}', 'staff', false, #{legacy_source_id ? connection.quote(legacy_source_id) : 'NULL'}, now(), now())"
  end

  def event_sql(tax_return, legacy_source_id:, event_type: "return_created")
    "INSERT INTO tax_return_workflow_events (organization_id, tax_return_id, event_type, description, actor_type, " \
      "legacy_source_id) VALUES (#{organization.id}, #{tax_return.id}, '#{event_type}', 'Imported', 'system', " \
      "#{connection.quote(legacy_source_id)})"
  end

  let!(:tax_return) do
    TenantScope.with_tax_staff(organization.id) do
      client = TaxClient.create!(organization: organization, first_name: "Sample", last_name: "Filer")
      TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2025)
    end
  end

  it "registers the guards with DatabaseIntegrity" do
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
    snapshot = DatabaseIntegrity.snapshot_sql(connection)
    expect(snapshot).to include("only the Tax system scope imports a legacy submission",
      "OR NEW.legacy_uploaded_by_name IS NOT NULL OR NEW.legacy_source_id IS NOT NULL",
      "tax_return_workflow_events accept legacy_source_id only in the Tax system scope",
      "OR NEW.legacy_source_id IS DISTINCT FROM OLD.legacy_source_id",
      "a migrated submission''s legacy key never changes", "a migrated document''s legacy key never changes")
  end

  it "lets only the Tax system scope import an intake submission, and nobody change its legacy key" do
    enforce_as_runtime_role!
    anonymous_id = SecureRandom.uuid
    TenantScope.with_public_tax_intake(organization.id, anonymous_id) do
      refused(/only the Tax system scope imports a legacy submission/) do
        TaxIntakeSubmission.create!(submission_attributes(anonymous_id, legacy_source_id: "41"))
      end
    end
    submission = TenantScope.with_public_tax_intake(organization.id, anonymous_id) do
      TaxIntakeSubmission.create!(submission_attributes(anonymous_id))
    end

    TenantScope.with_public_tax_intake(organization.id, submission.id) do
      refused(/an intake session only records its own uploads|identity and upload token never change/) do
        connection.execute("UPDATE tax_intake_submissions SET legacy_source_id = '42' WHERE id = '#{submission.id}'")
      end
    end
    TenantScope.with_tax_staff(organization.id) do
      refused(/identity and upload token never change/) do
        connection.execute("UPDATE tax_intake_submissions SET legacy_source_id = '43' WHERE id = '#{submission.id}'")
      end
    end

    tax_system do
      imported = TaxIntakeSubmission.create!(submission_attributes(SecureRandom.uuid, legacy_source_id: "44"))
      expect(imported.reload.legacy_source_id).to eq("44")
    end
    TenantScope.with_tax_staff(organization.id) do
      refused(/a migrated submission's legacy key never changes/) do
        connection.execute("UPDATE tax_intake_submissions SET legacy_source_id = NULL WHERE legacy_source_id = '44'")
      end
    end
    # Not even the Tax system scope changes or clears an imported key.
    tax_system do
      refused(/a migrated submission's legacy key never changes/) do
        connection.execute("UPDATE tax_intake_submissions SET legacy_source_id = '45' WHERE legacy_source_id = '44'")
      end
      refused(/a migrated submission's legacy key never changes/) do
        connection.execute("UPDATE tax_intake_submissions SET legacy_source_id = NULL WHERE legacy_source_id = '44'")
      end
      # It may still record a key on a row that has none.
      expect(connection.exec_update("UPDATE tax_intake_submissions SET legacy_source_id = '46' WHERE id = '#{submission.id}'")).to eq(1)
    end
  end

  it "lets only the Tax system scope import a document, and nobody change its legacy key" do
    enforce_as_runtime_role!
    TenantScope.with_tax_staff(organization.id) do
      refused(/starts pending in quarantine/) { connection.execute(document_sql(tax_return, legacy_source_id: "51")) }
      connection.execute(document_sql(tax_return))
      refused(/scan state and file identity change only in the Tax system scope/) do
        connection.execute("UPDATE tax_return_documents SET legacy_source_id = '52' WHERE organization_id = #{organization.id}")
      end
    end

    tax_system do
      connection.execute(document_sql(tax_return, legacy_source_id: "53"))
      expect(TaxReturnDocument.for_organization(organization).where(legacy_source_id: "53").count).to eq(1)
    end
    TenantScope.with_tax_staff(organization.id) do
      refused(/a migrated document's legacy key never changes/) do
        connection.execute("UPDATE tax_return_documents SET legacy_source_id = NULL WHERE legacy_source_id = '53'")
      end
    end
    tax_system do
      refused(/a migrated document's legacy key never changes/) do
        connection.execute("UPDATE tax_return_documents SET legacy_source_id = '54' WHERE legacy_source_id = '53'")
      end
      refused(/a migrated document's legacy key never changes/) do
        connection.execute("UPDATE tax_return_documents SET legacy_source_id = NULL WHERE legacy_source_id = '53'")
      end
      expect(connection.exec_update("UPDATE tax_return_documents SET legacy_source_id = '55' " \
        "WHERE organization_id = #{organization.id} AND legacy_source_id IS NULL")).to eq(1)
    end
  end

  it "lets only the Tax system scope import a workflow event, so legacy event types stay import-only" do
    enforce_as_runtime_role!
    TenantScope.with_tax_staff(organization.id) do
      refused(/accept legacy_source_id only in the Tax system scope/) do
        connection.execute(event_sql(tax_return, legacy_source_id: "61"))
      end
      refused(/accept legacy_source_id only in the Tax system scope/) do
        TaxReturnWorkflowEvent.create!(organization: organization, tax_return: tax_return, event_type: "document_uploaded",
          description: "Imported", actor_type: "system", legacy_source_id: "62")
      end
    end

    tax_system do
      TaxReturnWorkflowEvent.create!(organization: organization, tax_return: tax_return, event_type: "document_uploaded",
        description: "Imported", actor_type: "system", legacy_source_id: "63")
      # payroll_app holds no UPDATE grant; the append-only trigger backs that up.
      refused(/permission denied for table tax_return_workflow_events|append-only/) do
        connection.execute("UPDATE tax_return_workflow_events SET legacy_source_id = '64' WHERE legacy_source_id = '63'")
      end
    end
  end
end
