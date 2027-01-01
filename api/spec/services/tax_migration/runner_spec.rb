# frozen_string_literal: true

require "rails_helper"

# p4.02 (#994) and p4.03 (#995): the full 23-table cornerstone-tax
# migration, run twice against the synthetic snapshot under the real
# non-owner payroll_app role.
RSpec.describe TaxMigration::Runner, :rls do
  include EnforcedRlsHelpers
  include ActiveJob::TestHelper

  let(:connection) { ActiveRecord::Base.connection }
  let!(:organization) { create(:organization) }
  let!(:operator) { create(:user, organization: organization, company: nil, role: :tax_only) }
  let(:storage_root) { Pathname(Dir.mktmpdir("tax-migration-storage")) }
  let(:tables) do
    TaxMigration::TablesOneToTwelve::TABLES.merge(TaxMigration::TablesThirteenToTwentyTwo::TABLES)
      .merge("users" => "tax_client_account_links")
  end
  let(:source_counts) do
    { "clients" => 7, "client_contacts" => 2, "dependents" => 2, "service_types" => 3, "service_tasks" => 3,
      "client_service_types" => 3, "workflow_stages" => 8, "tax_returns" => 6, "income_sources" => 3,
      "workflow_events" => 7, "documents" => 6, "intake_submissions" => 3, "operation_templates" => 2,
      "operation_template_tasks" => 5, "client_operation_assignments" => 2, "operation_cycles" => 2, "operation_tasks" => 3,
      "daily_tasks" => 3, "transmittals" => 2, "notifications" => 2, "settings" => 5, "audit_logs" => 10, "users" => 7 }
  end
  # Rows each table leaves out by rule: timekeeping and unmapped settings,
  # timekeeping-only audit entries, and staff or client logins kept only as
  # history.
  let(:excluded_counts) { Hash.new(0).merge("settings" => 2, "audit_logs" => 5, "users" => 3) }

  before do
    stub_const("TaxDocumentStorage::LOCAL_ROOT", storage_root)
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after do
    FileUtils.rm_rf(storage_root)
    RlsDatabase.reset_isolated_runtime_cache!
  end

  def runner(snapshot, organization: self.organization, **options)
    described_class.new(organization: organization, operator: operator, source: snapshot.source, objects: snapshot.objects,
      bank_decryptor: snapshot.decryptor, **options)
  end

  def tax_system(&)
    TenantScope.as_tax_system(reason: "Inspect the migration", actor: "spec", &)
  end

  # Every run appends its own Tax system scope entry, so only imported
  # audit entries are counted.
  def row_counts(organization = self.organization)
    tax_system do
      (tables.values + %w[legacy_tax_id_mappings]).index_with do |table|
        legacy = " AND legacy_source_id IS NOT NULL" if table == "tax_audit_logs"
        connection.select_value("SELECT count(*) FROM #{table} WHERE organization_id = #{organization.id}#{legacy}")
      end
    end
  end

  # A tax_only Payroll login with an active Tax staff grant.
  def staff_login(tax_role = "employee", user: nil)
    user ||= create(:user, organization: organization, company: nil, role: :tax_only)
    grant = TenantScope.as_system(reason: "Grant Tax staff access for the spec") do
      TaxStaffAccessGrant.create!(organization: organization, user: user, tax_role: tax_role, status: "active",
        granted_at: Time.current)
    end
    [ user, grant ]
  end

  # Payroll logins for legacy staff 1-3 (admin, employee and placeholder) and
  # the stale link (6), and the matching fixture arguments.
  def bound_staff
    logins = { admin: staff_login("admin"), employee: staff_login(user: operator), placeholder: staff_login,
               stale: staff_login }
    { payroll_user_ids: logins.transform_values { |user, _grant| user.id },
      payroll_grant_ids: logins.transform_values { |_user, grant| grant.id } }
  end

  def stored_files
    Dir.glob(storage_root.join("**/*")).select { |path| File.file?(path) }
  end

  def capture_logs
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    logger.level = :debug
    previous = [ Rails.logger, ActiveRecord::Base.logger ]
    Rails.logger = logger
    ActiveRecord::Base.logger = logger
    result = yield
    [ result, io.string ]
  ensure
    Rails.logger, ActiveRecord::Base.logger = previous
  end

  # The snapshot with some tables' rows replaced (each row a Hash).
  def changed(snapshot, decryptor: snapshot.decryptor, **tables)
    rows = TaxMigration::Source::TABLES.to_h { |table| [ table, snapshot.source.rows(table) ] }
    tables.each { |table, change| rows[table.to_s] = rows[table.to_s].map { |row| change.call(row.dup) } }
    TaxMigrationFixture::Snapshot.new(TaxMigration::MemorySource.new(rows), snapshot.objects, decryptor)
  end

  [ [ 3, false ], [ 4, true ] ].product([ %w[individual notice], %w[notice individual] ]).each do |(stage_id, flagged), (original, corrected)|
    it "reimports a legacy #{original} corrected to #{corrected} in the #{flagged ? 'flagged' : 'review'} stage" do
      snapshot = changed(TaxMigrationFixture.build(large_documents: false), tax_returns: ->(row) {
        row["id"] == 1 ? row.merge("workflow_stage_id" => stage_id, "return_type" => original) : row
      })
      enforce_as_runtime_role!
      expect(runner(snapshot, enqueue_scans: false).run!).to be_ok
      native_id = tax_system { LegacyTaxIdMapping.native_ids(organization, "tax_return").fetch(1) }
      refreshed = changed(snapshot, tax_returns: ->(row) {
        row["id"] == 1 ? row.merge("return_type" => corrected, "form_type" => "Corrected form") : row
      })

      report = runner(refreshed, enqueue_scans: false).run!

      expect(report).to be_ok
      expect(report.stats.fetch("tax_returns")).to include("updated" => 1)
      tax_system do
        expect(TaxReturn.find(native_id)).to have_attributes(return_type: corrected, form_type: "Corrected form",
          review_rule_exempt: flagged && corrected == "individual", review_approval_event_id: nil)
      end
    end
  end

  it "clears letter details when a refreshed legacy notice becomes a return" do
    snapshot = changed(TaxMigrationFixture.build(large_documents: false), tax_returns: ->(row) {
      row["id"] == 1 ? row.merge("return_type" => "notice") : row
    })
    enforce_as_runtime_role!
    expect(runner(snapshot, enqueue_scans: false).run!).to be_ok
    native_id = tax_system { LegacyTaxIdMapping.native_ids(organization, "tax_return").fetch(1) }
    tax_system do
      TaxReturn.find(native_id).update!(letter_subject: "Benefit statement", letter_printed_on: Date.new(2026, 12, 1), letter_agency: "ssa")
    end

    refreshed = changed(snapshot, tax_returns: ->(row) {
      row["id"] == 1 ? row.merge("return_type" => "individual") : row
    })
    expect(runner(refreshed, enqueue_scans: false).run!).to be_ok
    expect(tax_system { TaxReturn.find(native_id) }).to have_attributes(
      return_type: "individual", letter_subject: nil, letter_printed_on: nil, letter_agency: nil
    )
  end

  it "reconciles a refreshed snapshot, including adopted returns, and preserves Payroll review actions" do
    staff = bound_staff
    snapshot = changed(TaxMigrationFixture.build(large_documents: false, **staff), tax_returns: ->(row) {
      [ 1, 3, 4, 5 ].include?(row["id"]) ? row.merge("workflow_stage_id" => 3) : row
    })
    enforce_as_runtime_role!
    expect(runner(snapshot, enqueue_scans: false).run!).to be_ok

    staff_users = TenantScope.as_system(reason: "Load the review fixture staff") do
      staff[:payroll_user_ids].slice(:employee, :admin).transform_values { |id| User.find(id) }
    end
    preserved = TenantScope.with_tax_staff(organization.id) do
      returns = TaxReturn.for_organization(organization).where(legacy_source_id: %w[4 5]).index_by(&:legacy_source_id)
      returns.each_value { |record| record.update!(assigned_to: staff_users.fetch(:employee), reviewed_by: staff_users.fetch(:admin)) }
      approved, sent_back = returns.values_at("4", "5")
      reviewer = staff_users.fetch(:admin)
      TaxReturns::Review.new(approved, actor: reviewer, admin: true)
        .approve!(version: approved.tax_review_version, reason: nil, move_to_next_stage: false)
      note = TaxReturns::Review.new(sent_back, actor: reviewer, admin: true).send_back!(version: sent_back.tax_review_version, note: "Check the form")
      TaxReturnWorkflowEvent.record!(sent_back, reviewer, "sent_back", "Sent back: #{note}")
      returns.transform_values { |record| record.reload.attributes }
    end

    TenantScope.with_tax_staff(organization.id) do
      client_id = LegacyTaxIdMapping.native_ids(organization, "tax_client").fetch(1)
      TaxReturn.create!(organization: organization, tax_client_id: client_id, tax_year: 2023, legacy_source_id: "7")
    end
    refresh = changed(snapshot, tax_returns: ->(row) {
      case row["id"]
      when 1 then row.merge("workflow_stage_id" => 4)
      when 2 then row.merge("tax_year" => 2024, "form_type" => "Corrected 1040", "tax_outcome_amount_cents" => 4_500)
      when 3 then row.merge("workflow_stage_id" => 5, "filing_status" => "filed_irs", "filed_at" => Time.utc(2026, 6, 1))
      when 4, 5 then row.merge("workflow_stage_id" => 4, "base_fee_cents" => 5_000)
      else row
      end
    })
    rows = TaxMigration::Source::TABLES.index_with { |table| refresh.source.rows(table) }
    rows["tax_returns"] += [ TaxMigrationFixture.tax_return(7, 1, tax_year: 2023, workflow_stage_id: 4) ]
    refreshed = TaxMigrationFixture::Snapshot.new(TaxMigration::MemorySource.new(rows), refresh.objects, refresh.decryptor)

    second = runner(refreshed, enqueue_scans: false).run!
    expect(second).to be_ok
    expect(second.stats.fetch("tax_returns")).to include("updated" => 4, "skipped" => 2)
    expect(second.adjustments).to include("tax_return_reviewed_in_payroll" => 2)
    tax_system do
      returns = TaxReturn.for_organization(organization).index_by(&:legacy_source_id)
      expect(returns.values_at("1", "2", "3", "7")).to all(have_attributes(review_rule_exempt: true))
      expect(returns.fetch("2")).to have_attributes(tax_year: 2024, form_type: "Corrected 1040", tax_outcome_amount_cents: 4_500)
      expect(returns.fetch("3")).to have_attributes(filing_status: "filed_irs")
      expect(returns.slice("4", "5").transform_values(&:attributes)).to eq(preserved)
      expect(LegacyTaxIdMapping.native_ids(organization, "tax_return").fetch(7)).to eq(returns.fetch("7").id)
    end
    third = runner(refreshed, enqueue_scans: false).run!
    expect(third).to be_ok
    expect(third.stats.fetch("tax_returns")).to eq("created" => 0, "updated" => 0, "unchanged" => 5, "skipped" => 2)
  end

  def work_hour_state
    [ WorkHourClientLink, WorkHourStaffLink, WorkHourRow ].to_h do |model|
      [ model.name, model.where(organization_id: organization.id).order(:id).map { |row| row.attributes.except("updated_at") } ]
    end
  end

  it "migrates all 23 tables twice with identical counts, exact cents, verified 50 MB documents and a clean crosswalk" do
    snapshot = TaxMigrationFixture.build(**bound_staff)
    TaxMigrationFixture.seed_overlapping_work_hours!(organization)
    work_hours_before = work_hour_state
    enforce_as_runtime_role!

    first, logs = nil
    expect do
      first, logs = capture_logs { runner(snapshot).run! }
    end.to have_enqueued_job(ScanTaxReturnDocumentJob).exactly(6).times
    expect(TaxServiceCatalogSyncJob).not_to have_been_enqueued

    expect(first).to be_ok
    # The firm's internal client already exists in Payroll; the legacy one is adopted onto it.
    expect(first.stats.transform_values { |counts| counts["created"] + counts["updated"] + counts["skipped"] })
      .to eq(source_counts)
    expect(first.stats.transform_values { |counts| counts["skipped"] }).to eq(source_counts.to_h { |table, _| [ table, excluded_counts[table] ] })
    expect(first.stats["clients"]).to eq("created" => 6, "updated" => 1, "unchanged" => 0, "skipped" => 0)
    # One settings row, created by the first firm key and updated by the next two.
    expect(first.stats["settings"]).to eq("created" => 1, "updated" => 2, "unchanged" => 0, "skipped" => 2)
    expect(first.parity.tables).to eq(source_counts.to_h do |table, count|
      [ table, { "source" => count, "migrated" => count - excluded_counts[table], "excluded" => excluded_counts[table] } ]
    end)
    expect(first.parity.cents).to eq(
      "base_fee_cents" => { "source" => 55_000, "migrated" => 55_000 },
      "fee_line_items_cents" => { "source" => 19_845, "migrated" => 19_845 },
      "discount_amount_cents" => { "source" => 3_500, "migrated" => 3_500 },
      "amount_paid_cents" => { "source" => 40_000, "migrated" => 40_000 },
      "tax_outcome_amount_cents" => { "source" => 128_506, "migrated" => 128_506 }
    )
    expect(first.parity.documents).to eq("source" => 6, "verified" => 6, "mismatched" => 0)
    expect(first.parity.crosswalk).to eq("tax_client" => 7, "practice_service_type" => 3, "practice_service_task" => 3,
      "tax_return" => 6, "practice_operation_template_task" => 5, "tax_user" => 3)
    expect(first.parity.users).to eq("active_staff" => 3, "historical_staff" => 2, "invited_clients" => 1,
      "clients_without_client" => 1, "clients_sharing_client" => 0)
    expect(first.parity.remapped).to eq("dependency_template_task_ids" => { "source" => 5, "matched" => 5 },
      "excluded_template_task_ids" => { "source" => 2, "matched" => 2 })
    expect(first.parity.transmittal_numbers).to eq("source" => 2, "matched" => 2)
    expect(first.parity.unredacted_digit_runs).to eq(0)
    expect(first.bank).to eq("encrypted" => 2, "plaintext" => 2)
    expect(first.adjustments).to eq(
      "audit_log_digit_runs_redacted" => 1, "audit_logs_timekeeping_excluded" => 5, "client_users_without_client" => 1,
      "clients_filing_status_other_needs_review" => 1, "daily_task_status_normalized" => 2, "dependent_name_filled" => 1, "discount_reason_filled" => 1,
      "documents_hidden_staff_drafts" => 1, "intake_bank_values_scrubbed" => 1, "intake_needs_review_unresolved" => 1,
      "operation_task_completed_at_filled" => 1, "operation_task_proof_link_moved_to_note" => 1,
      "operation_task_started_at_filled" => 1, "payer_name_filled" => 1, "payroll_assignments_active" => 1,
      "payroll_templates_deactivated" => 1, "settings_timekeeping_excluded" => 1, "settings_unmapped_excluded" => 1,
      "signature_waived_for_history" => 1, "staff_references_unbound" => 5, "template_task_due_offset_dropped" => 1,
      "template_task_due_offset_hours_converted" => 1, "transmittal_timestamps_filled" => 1
    )
    counts = row_counts

    second = nil
    expect { second = runner(snapshot).run! }.not_to have_enqueued_job(ScanTaxReturnDocumentJob)
    expect(second).to be_ok
    expect(second.stats.values.map { |outcome| outcome.values_at("created", "updated") }).to all(eq([ 0, 0 ]))
    expect(second.stats.transform_values { |outcome| outcome["unchanged"] })
      .to eq(source_counts.to_h { |table, count| [ table, count - excluded_counts[table] ] })
    expect(second.stats.transform_values { |outcome| outcome["skipped"] }).to eq(first.stats.transform_values { |outcome| outcome["skipped"] })
    expect(second.adjustments).to eq(first.adjustments)
    expect(row_counts).to eq(counts)
    expect(second.parity.to_h).to eq(first.parity.to_h)

    # Payroll work_hour_* rows still hold their legacy IDs for p4.04.
    expect(work_hour_state).to eq(work_hours_before)

    # Nothing taxpayer-identifying reaches the logs or the report.
    secrets = TaxMigrationFixture::BANK_VALUES + [ TaxMigrationFixture::LEGACY_PRIMARY_KEY, TaxMigrationFixture::LEGACY_SALT,
      TaxMigrationFixture::PLAINTEXT_ROUTING.scan(/.{3}/).join("-") ]
    audit_metadata = tax_system do
      connection.select_values("SELECT metadata::text FROM tax_audit_logs WHERE organization_id = #{organization.id}").join
    end
    secrets.each do |secret|
      expect(logs).not_to include(secret)
      expect(first.to_h.to_json).not_to include(secret)
      expect(audit_metadata).not_to include(secret)
    end
    expect(first.to_h.to_json).not_to include("example.test", "Taxpayer", "1980-04-02")
  end

  it "re-encrypts legacy bank rows, keeps attribution and maps every Tables 1-12 field" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    enforce_as_runtime_role!
    runner(snapshot, enqueue_scans: false).run!

    tax_system do
      clients = LegacyTaxIdMapping.native_ids(organization, "tax_client")
      encrypted = TaxClient.find(clients.fetch(1))
      plaintext = TaxClient.find(clients.fetch(2))
      expect(encrypted).to have_attributes(bank_routing_number: TaxMigrationFixture::ENCRYPTED_ROUTING,
        bank_account_number: TaxMigrationFixture::ENCRYPTED_ACCOUNT, bank_account_type: "checking", date_of_birth: "1980-04-02",
        filing_status: "married_filing_jointly", legacy_source_id: "1")
      expect(plaintext).to have_attributes(bank_routing_number: TaxMigrationFixture::PLAINTEXT_ROUTING,
        bank_account_number: TaxMigrationFixture::PLAINTEXT_ACCOUNT, filing_status: "qualifying_surviving_spouse")
      raw = connection.select_rows("SELECT bank_routing_number, bank_account_number, date_of_birth FROM tax_clients " \
        "WHERE id IN (#{encrypted.id}, #{plaintext.id})").flatten
      expect(raw).to all(be_present)
      (TaxMigrationFixture::BANK_VALUES + [ "1980-04-02" ]).each { |value| expect(raw.join).not_to include(value) }
      # Under Payroll's keys now: the legacy keys can't read the new ciphertext.
      expect { snapshot.decryptor.read(raw.first) }.to raise_error(TaxMigration::DecryptionFailed)

      # Each legacy form's filing status, padded or mixed-case, as Payroll's;
      # "other" has none, so it is cleared for staff to set.
      expect(clients.except(5).transform_values { |id| TaxClient.find(id).filing_status }).to eq(
        1 => "married_filing_jointly", 2 => "qualifying_surviving_spouse", 3 => "married_filing_separately", 4 => nil,
        6 => "married_filing_jointly", 7 => "head_of_household")
      expect(TaxClient.find(clients.fetch(3))).to have_attributes(client_type: "business")
      expect(TaxClient.find(clients.fetch(7))).to have_attributes(notification_preference: "email")
      expect(TaxClient.find(clients.fetch(4))).to have_attributes(archived_by_id: operator.id, archived_at: be_present)
      expect(TaxClient.find(clients.fetch(5))).to have_attributes(system_kind: "internal", legacy_source_id: "5")
      expect(TaxClient.for_organization(organization).where(system_kind: "internal").count).to eq(1)
      expect(TaxDependent.for_organization(organization).find_by!(legacy_source_id: "2").name)
        .to eq(TaxMigration::TablesOneToTwelve::UNNAMED_DEPENDENT)

      types = LegacyTaxIdMapping.native_ids(organization, "practice_service_type")
      expect(PracticeServiceType.find(types.fetch(2))).to have_attributes(name: "Bookkeeping", is_active: false, color: nil)
      expect(PracticeServiceType.find(types.fetch(1)).name).to eq("Individual Return")
      expect(PracticeServiceTask.find(LegacyTaxIdMapping.native_ids(organization, "practice_service_task").fetch(1)).name)
        .to eq("Prepare return")
      tasks = LegacyTaxIdMapping.native_ids(organization, "practice_service_task")
      expect(PracticeServiceTask.find(tasks.fetch(3)).practice_service_type_id).to eq(types.fetch(2))

      stages = TaxWorkflowStage.for_organization(organization).index_by(&:slug)
      expect(stages.fetch("ready_to_sign")).to have_attributes(requests_signature_on_entry: true, portal_action_kind: "ready_to_sign",
        platform_default_key: "ready_to_sign")
      expect(stages.fetch("filing")).to have_attributes(requires_signature_before_entry: true, is_terminal: false)
      expect(stages.fetch("complete")).to have_attributes(requires_signature_before_entry: true, is_terminal: true)
      expect(stages.fetch("waiting_on_irs")).to have_attributes(name: "Waiting on IRS", requires_signature_before_entry: false,
        requests_signature_on_entry: false, is_terminal: false, portal_action_kind: "none", platform_default_key: nil)

      returns = LegacyTaxIdMapping.native_ids(organization, "tax_return")
      expect(TaxReturn.find(returns.fetch(1))).to have_attributes(assigned_to_id: nil, reviewed_by_id: nil,
        legacy_assigned_actor_name: "Preparer Bravo", legacy_reviewed_actor_name: "Former Reviewer",
        payment_status: "partially_paid", tax_outcome_amount_cents: 123_456, stage: stages.fetch("in_preparation"))
      first_return = TaxReturn.find(returns.fetch(1))
      expect(first_return.fee_line_items).to eq([ { "label" => "Schedule C", "amount_cents" => 7_500 },
        { "label" => TaxMigrationFixture::LONG_FEE_LABEL.first(120).strip, "amount_cents" => 0 } ])
      # Staff can still edit an imported return: it passes TaxReturn's own validations.
      expect(first_return).to be_valid
      expect(TaxReturnIncomeSource.for_organization(organization).find_by!(legacy_source_id: "1"))
        .to have_attributes(payer_name: "Employer Sample", source_type: "w2")
      expect(TaxReturn.find(returns.fetch(2))).to have_attributes(signature_status: "waived", filing_status: "filed_irs",
        stage: stages.fetch("complete"), review_rule_exempt: true)
      expect(TaxReturn.find(returns.fetch(3))).to have_attributes(signature_status: "requested",
        discount_reason: TaxMigration::TablesOneToTwelve::DISCOUNT_REASON,
        fee_line_items: [ { "label" => "Payroll filings", "amount_cents" => 12_345 } ])

      events = TaxReturnWorkflowEvent.for_organization(organization).index_by(&:legacy_source_id)
      expect(events.fetch("4")).to have_attributes(actor_type: "legacy", actor_user_id: nil, legacy_actor_name: "Former Reviewer",
        legacy_actor_email: "former.reviewer@example.test", occurred_at: TaxMigrationFixture.at(-46))
      expect(events.fetch("5")).to have_attributes(actor_type: "system", legacy_actor_name: nil, description: "Filing updated")
      expect(events.fetch("6")).to have_attributes(event_type: "note_added", legacy_actor_name: "Placeholder Staff")

      documents = TaxReturnDocument.for_organization(organization).index_by(&:legacy_source_id)
      expect(documents.values).to all(have_attributes(scan_status: "pending", storage_key: nil, upload_source: "legacy_import",
        uploaded_by_id: nil, quarantine_key: start_with("tax_quarantine/org/#{organization.id}/tax_returns/")))
      expect(documents.fetch("2")).to have_attributes(client_visible: false, category: "draft_return",
        legacy_uploaded_by_name: "Preparer Bravo")
      expect(documents.fetch("1")).to have_attributes(client_visible: true, category: "w2", legacy_uploaded_by_name: "Taxpayer One")
      expect(documents.fetch("3")).to have_attributes(client_visible: true, legacy_uploaded_by_name: "Public intake form",
        filename: "id card.jpg")
      expect(documents.fetch("6")).to have_attributes(content_type: "text/plain", category: "other")
      expect(TaxReturnDocument.portal_visible.where(organization_id: organization.id)).to be_empty

      submissions = TaxIntakeSubmission.for_organization(organization).index_by(&:legacy_source_id)
      expect(submissions.transform_values(&:status)).to eq("1" => "kept_separate", "2" => "approved_new", "3" => "merged")
      expect(submissions.values).to all(have_attributes(upload_token_revoked_at: be_present, source: "public_intake"))
      expect(submissions.fetch("1").matched_tax_client_id).to eq(clients.fetch(1))
      expect(submissions.fetch("1").payload).to include("bank_details_scrubbed" => true, "first_name" => "Taxpayer")
      expect(submissions.fetch("1").payload.keys).not_to include("bank_routing_number", "bank_account_number")
      raw_payloads = connection.select_values("SELECT payload FROM tax_intake_submissions WHERE organization_id = #{organization.id}")
      expect(raw_payloads.join).not_to include("taxpayer.one@example.test")
    end

    # The fresh token is revoked: even its own intake scope can't record an upload.
    submission = tax_system { TaxIntakeSubmission.for_organization(organization).find_by!(legacy_source_id: "2") }
    TenantScope.with_public_tax_intake(organization.id, submission.id) do
      expect(connection.exec_update("UPDATE tax_intake_submissions SET upload_files_count = upload_files_count + 1")).to eq(0)
    end
  end

  it "refuses a demo organization before writing a row or an object" do
    demo = create(:organization, demo: true)
    snapshot = TaxMigrationFixture.build(large_documents: false)
    audit_entries = -> { tax_system { TaxAuditLog.where(organization_id: demo.id).count } }

    expect { runner(snapshot, organization: demo).run! }.to raise_error(TaxMigration::Refused, /demo organization/)
    expect(row_counts(demo).values).to all(eq(0))
    expect(audit_entries.call).to eq(0)
    expect(stored_files).to be_empty
  end

  it "fails closed before writing anything when the isolated Tax runtime isn't verified" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    TenantScope.as_tax_system(reason: "Break crosswalk isolation", actor: "spec") do
      connection.execute("ALTER TABLE legacy_tax_id_mappings NO FORCE ROW LEVEL SECURITY")
    end
    RlsDatabase.reset_isolated_runtime_cache!

    expect { runner(snapshot).run! }
      .to raise_error(TaxMigration::Refused, /legacy_tax_id_mappings must FORCE row level security/)
    expect(row_counts.values).to all(eq(0))
    expect(tax_system { TaxAuditLog.where(organization_id: organization.id).count }).to eq(0)
    expect(stored_files).to be_empty
  end

  it "binds active staff on Tables 1-12 and keeps the bindings and a scanned document in the vault on a rerun" do
    staff = bound_staff
    snapshot = TaxMigrationFixture.build(large_documents: false, **staff)
    enforce_as_runtime_role!
    runner(snapshot, enqueue_scans: false).run!
    storage = TaxDocumentStorage.new
    employee = staff[:payroll_user_ids].fetch(:employee)

    document, tax_return_id = tax_system do
      tax_return_id = LegacyTaxIdMapping.native_ids(organization, "tax_return").fetch(1)
      # Legacy 2 (active, grant-linked) is bound; legacy 4 (terminated) is a name only.
      expect(TaxReturn.find(tax_return_id)).to have_attributes(assigned_to_id: employee, reviewed_by_id: nil,
        review_preparer_ids: [ employee ], legacy_assigned_actor_name: "Preparer Bravo", legacy_reviewed_actor_name: "Former Reviewer")
      events = TaxReturnWorkflowEvent.for_organization(organization).index_by(&:legacy_source_id)
      expect(events.fetch("3")).to have_attributes(actor_type: "legacy", actor_user_id: employee, legacy_actor_name: "Preparer Bravo")
      expect(events.fetch("4")).to have_attributes(actor_user_id: nil, legacy_actor_name: "Former Reviewer")
      expect(TaxReturnDocument.for_organization(organization).find_by!(legacy_source_id: "2"))
        .to have_attributes(uploaded_by_id: employee, legacy_uploaded_by_name: "Preparer Bravo")
      # The portal client who uploaded document 1 is never a staff login.
      expect(TaxReturnDocument.for_organization(organization).find_by!(legacy_source_id: "1").uploaded_by_id).to be_nil
      expect(TaxIntakeSubmission.for_organization(organization).find_by!(legacy_source_id: "3").reviewed_by_id)
        .to eq(staff[:payroll_user_ids].fetch(:admin))
      # The scan job's clean path: promote to the vault and drop quarantine.
      document = TaxReturnDocument.for_organization(organization).find_by!(legacy_source_id: "1")
      vault_key = TaxDocumentStorage.key_for(TaxDocumentStorage::VAULT_PREFIX, organization_id: organization.id,
        tax_return_id: document.tax_return_id, filename: document.filename)
      storage.promote!(document.quarantine_key, vault_key, content_type: document.content_type,
        checksum: document.checksum_sha256, byte_size: document.byte_size)
      storage.delete(document.quarantine_key)
      document.update!(scan_status: "clean", scanned_at: Time.current, storage_key: vault_key, quarantine_key: nil)
      [ document.reload, tax_return_id ]
    end

    second = nil
    expect { second = runner(snapshot).run! }.not_to have_enqueued_job(ScanTaxReturnDocumentJob)
    expect(second).to be_ok
    expect(second.parity.documents).to eq("source" => 6, "verified" => 6, "mismatched" => 0)
    expect(second.stats.values.map { |outcome| outcome.values_at("created", "updated") }).to all(eq([ 0, 0 ]))
    tax_system do
      expect(TaxReturn.find(tax_return_id)).to have_attributes(assigned_to_id: employee, reviewed_by_id: nil)
      expect(document.reload).to have_attributes(scan_status: "clean", quarantine_key: nil,
        storage_key: start_with(TaxDocumentStorage::VAULT_PREFIX))
    end
    expect(stored_files.count { |path| path.include?("/quarantine/") && path.include?("legacy-1/") }).to eq(0)
  end

  it "leaves no quarantine object behind when a document row can't be written" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    allow_any_instance_of(TaxReturnDocument).to receive(:save!).and_raise(ActiveRecord::RecordInvalid.new(TaxReturnDocument.new))

    expect { runner(snapshot, enqueue_scans: false).run! }
      .to raise_error(TaxMigration::RecordFailed, /\Adocuments legacy row 1 failed: invalid/)
    expect(stored_files).to be_empty

    # A failed cleanup is logged and never hides the row's own error.
    allow_any_instance_of(TaxDocumentStorage).to receive(:delete).and_raise(TaxDocumentStorage::StorageError, "unavailable")
    allow(PayrollTelemetry).to receive(:log).and_call_original
    expect { runner(snapshot, enqueue_scans: false).run! }
      .to raise_error(TaxMigration::RecordFailed, /\Adocuments legacy row 1 failed/)
    expect(PayrollTelemetry).to have_received(:log)
      .with(:warn, "tax_migration_quarantine_cleanup_failed", error_class: "TaxDocumentStorage::StorageError")
  end

  it "refuses an inactive or Tax client operator" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    operator.update_columns(active: false)
    expect { runner(snapshot).run! }.to raise_error(TaxMigration::Refused, /active staff operator/)
    operator.update_columns(active: true, role: User.roles.fetch("tax_client"))
    expect { runner(snapshot).run! }.to raise_error(TaxMigration::Refused, /active staff operator/)
    expect(row_counts.values).to all(eq(0))
  end

  it "starts an imported document's pending age now, not at its legacy timestamp" do
    snapshot = changed(TaxMigrationFixture.build(large_documents: false),
      documents: ->(row) { row.merge("created_at" => Time.utc(2024, 3, 1), "updated_at" => Time.utc(2024, 3, 2)) })
    started = Time.current
    runner(snapshot, enqueue_scans: false).run!

    tax_system do
      documents = TaxReturnDocument.for_organization(organization)
      expect(documents.map(&:created_at)).to all(eq(Time.utc(2024, 3, 1)))
      expect(documents.map(&:updated_at)).to all(be >= started.floor)
      # What TaxDocumentScanRecoveryJob would treat as stuck right away: nothing.
      expect(documents.where(scan_status: "pending", updated_at: ...(Time.current - TaxDocumentScanRecoveryJob::STALE_AFTER)))
        .to be_empty
    end
    expect(runner(snapshot, enqueue_scans: false).run!.stats["documents"]).to eq("created" => 0, "updated" => 0, "unchanged" => 6,
      "skipped" => 0)
  end

  it "keeps who archived a client when a later run is by another operator" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    runner(snapshot, enqueue_scans: false).run!
    other = create(:user, organization: organization, company: nil, role: :tax_only)

    second = described_class.new(organization: organization, operator: other, source: snapshot.source,
      objects: snapshot.objects, bank_decryptor: snapshot.decryptor, enqueue_scans: false).run!
    expect(second.stats["clients"]).to eq("created" => 0, "updated" => 0, "unchanged" => 7, "skipped" => 0)
    archived = tax_system { TaxClient.find(LegacyTaxIdMapping.native_ids(organization, "tax_client").fetch(4)) }
    expect(archived.archived_by_id).to eq(operator.id)
  end

  it "never maps two legacy stages onto one Payroll stage when an admin renamed a default" do
    renamed = tax_system do
      TaxWorkflowStage.create!(organization: organization, slug: "closed", name: "Closed", platform_default_key: "complete",
        requires_signature_before_entry: true, is_terminal: true, position: 90)
    end
    base = TaxMigrationFixture.build(large_documents: false)
    rows = TaxMigration::Source::TABLES.to_h { |table| [ table, base.source.rows(table) ] }
    rows["workflow_stages"] += [ { "id" => 9, "slug" => "closed", "name" => "Closed (legacy)", "description" => nil,
      "color" => nil, "position" => 9, "is_active" => true, "notify_client" => false, **TaxMigrationFixture.stamps(-100) } ]
    snapshot = TaxMigrationFixture::Snapshot.new(TaxMigration::MemorySource.new(rows), base.objects, base.decryptor)

    first = runner(snapshot, enqueue_scans: false).run!
    expect(first).to be_ok
    expect(first.adjustments).to include("workflow_stage_slug_disambiguated" => 1)
    tax_system do
      stages = TaxWorkflowStage.for_organization(organization).index_by(&:slug)
      # Legacy "complete" took the renamed default; the custom legacy "closed" got its own stage.
      expect(stages.fetch("closed")).to have_attributes(id: renamed.id, platform_default_key: "complete", is_terminal: true)
      expect(stages.fetch("closed_legacy")).to have_attributes(name: "Closed (legacy)", platform_default_key: nil,
        is_terminal: false, requires_signature_before_entry: false)
      expect(TaxReturn.find(LegacyTaxIdMapping.native_ids(organization, "tax_return").fetch(2)).tax_workflow_stage_id)
        .to eq(renamed.id)
    end
    second = runner(snapshot, enqueue_scans: false).run!
    expect(second.stats["workflow_stages"]).to eq("created" => 0, "updated" => 0, "unchanged" => 9, "skipped" => 0)
    expect(second.adjustments).not_to include("workflow_stage_slug_disambiguated")
  end

  # CodeRabbit r4898521623 on #1251: exact slug matches are claimed before
  # any "_legacy" fallback.
  it "lets a legacy <slug>_legacy stage claim its exact match before <slug> falls back to it" do
    custom = tax_system do
      TaxWorkflowStage.create!(organization: organization, slug: "closed_legacy", name: "Closed (old)", position: 91)
    end
    base = TaxMigrationFixture.build(large_documents: false)
    rows = TaxMigration::Source::TABLES.to_h { |table| [ table, base.source.rows(table) ] }
    rows["workflow_stages"] += [
      { "id" => 9, "slug" => "closed", "name" => "Closed", "description" => nil, "color" => nil, "position" => 9,
        "is_active" => true, "notify_client" => false, **TaxMigrationFixture.stamps(-100) },
      { "id" => 10, "slug" => "closed_legacy", "name" => "Closed earlier", "description" => nil, "color" => nil, "position" => 10,
        "is_active" => true, "notify_client" => false, **TaxMigrationFixture.stamps(-100) }
    ]
    snapshot = TaxMigrationFixture::Snapshot.new(TaxMigration::MemorySource.new(rows), base.objects, base.decryptor)

    first = runner(snapshot, enqueue_scans: false).run!
    expect(first).to be_ok
    expect(first.adjustments).not_to include("workflow_stage_slug_disambiguated")
    tax_system do
      stages = TaxWorkflowStage.for_organization(organization).index_by(&:slug)
      expect(stages.fetch("closed_legacy")).to have_attributes(id: custom.id, name: "Closed earlier")
      expect(stages.fetch("closed")).to have_attributes(name: "Closed", platform_default_key: nil)
      expect(stages.keys).not_to include("closed_legacy_legacy")
    end
    expect(runner(snapshot, enqueue_scans: false).run!.stats["workflow_stages"])
      .to eq("created" => 0, "updated" => 0, "unchanged" => 10, "skipped" => 0)

    # With "closed" also held by a renamed default, legacy "closed" has no
    # stage left to take: the row fails cleanly instead of stealing one.
    other = create(:organization)
    tax_system do
      TaxWorkflowStage.create!(organization: other, slug: "closed", name: "Closed", platform_default_key: "complete",
        requires_signature_before_entry: true, is_terminal: true, position: 90)
      TaxWorkflowStage.create!(organization: other, slug: "closed_legacy", name: "Closed (old)", position: 91)
    end
    expect { runner(snapshot, organization: other, enqueue_scans: false).run! }
      .to raise_error(TaxMigration::RecordFailed, "workflow_stages legacy row 9 failed: slug conflict")
    expect(tax_system { TaxWorkflowStage.for_organization(other).find_by!(slug: "closed_legacy").name }).to eq("Closed (old)")
  end

  # CodeRabbit on #1263: a "<slug>_legacy" fallback never takes a slug
  # another legacy stage is named, even when no Payroll stage holds it yet.
  it "refuses, before writing a stage, a legacy <slug> whose only fallback another legacy stage is named" do
    tax_system do
      TaxWorkflowStage.create!(organization: organization, slug: "closed", name: "Closed", platform_default_key: "complete",
        requires_signature_before_entry: true, is_terminal: true, position: 90)
    end
    base = TaxMigrationFixture.build(large_documents: false)
    rows = TaxMigration::Source::TABLES.to_h { |table| [ table, base.source.rows(table) ] }
    rows["workflow_stages"] += [
      { "id" => 9, "slug" => "closed", "name" => "Closed", "description" => nil, "color" => nil, "position" => 9,
        "is_active" => true, "notify_client" => false, **TaxMigrationFixture.stamps(-100) },
      { "id" => 10, "slug" => "closed_legacy", "name" => "Closed earlier", "description" => nil, "color" => nil, "position" => 10,
        "is_active" => true, "notify_client" => false, **TaxMigrationFixture.stamps(-100) }
    ]
    snapshot = TaxMigrationFixture::Snapshot.new(TaxMigration::MemorySource.new(rows), base.objects, base.decryptor)
    stages_before = tax_system { TaxWorkflowStage.for_organization(organization).order(:id).pluck(:id, :slug, :name) }

    2.times do
      expect { runner(snapshot, enqueue_scans: false).run! }
        .to raise_error(TaxMigration::RecordFailed, "workflow_stages legacy row 9 failed: slug conflict")
      expect(tax_system { TaxWorkflowStage.for_organization(organization).order(:id).pluck(:id, :slug, :name) }).to eq(stages_before)
    end
  end

  it "keeps a reviewer Payroll staff set when the legacy reviewer isn't bound" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    runner(snapshot, enqueue_scans: false).run!
    reviewer, = staff_login
    tax_return_id = tax_system { LegacyTaxIdMapping.native_ids(organization, "tax_return").fetch(1) }
    # Legacy return 1's reviewer (4) is terminated; staff assigned a live one.
    tax_system { TaxReturn.where(id: tax_return_id).update_all(reviewed_by_id: reviewer.id) }

    second = runner(snapshot, enqueue_scans: false).run!
    expect(second.stats["tax_returns"]).to include("updated" => 0)
    expect(tax_system { TaxReturn.find(tax_return_id) }).to have_attributes(reviewed_by_id: reviewer.id, assigned_to_id: nil,
      legacy_reviewed_actor_name: "Former Reviewer")
  end

  it "fills in a migrated document's uploader once that legacy user is bound, without touching the file" do
    unbound = TaxMigrationFixture.build(large_documents: false)
    runner(unbound, enqueue_scans: false).run!
    before = tax_system { TaxReturnDocument.for_organization(organization).index_by(&:legacy_source_id) }
    expect(before.values.map(&:uploaded_by_id)).to all(be_nil)

    staff = bound_staff
    bound = TaxMigrationFixture.build(large_documents: false, **staff)
    second = runner(bound, enqueue_scans: false).run!
    expect(second).to be_ok
    # Documents 2 and 6 (legacy 2) and 4 and 5 (legacy 1); 1 is the portal client's, 3 the intake's.
    expect(second.stats["documents"]).to eq("created" => 0, "updated" => 4, "unchanged" => 2, "skipped" => 0)
    after = tax_system { TaxReturnDocument.for_organization(organization).index_by(&:legacy_source_id) }
    expect(after.transform_values(&:uploaded_by_id)).to eq("1" => nil, "2" => staff[:payroll_user_ids][:employee],
      "3" => nil, "4" => staff[:payroll_user_ids][:admin], "5" => staff[:payroll_user_ids][:admin],
      "6" => staff[:payroll_user_ids][:employee])
    after.each do |id, document|
      expect(document.slice(:scan_status, :quarantine_key, :checksum_sha256, :updated_at))
        .to eq(before.fetch(id).slice(:scan_status, :quarantine_key, :checksum_sha256, :updated_at))
    end
    expect(runner(bound, enqueue_scans: false).run!.stats["documents"]).to include("updated" => 0, "unchanged" => 6)
  end

  it "fails closed when a migrated document's source file or return changes" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    runner(snapshot, enqueue_scans: false).run!
    drifted = changed(snapshot, documents: ->(row) { row["id"] == 1 ? row.merge("filename" => "renamed.pdf") : row })

    expect { runner(drifted, enqueue_scans: false).run! }.to raise_error(TaxMigration::RecordFailed) do |error|
      expect(error.message).to eq("documents legacy row 1 failed: source changed filename")
    end
  end

  it "names the legacy row in a bank decryption failure and keeps the error's class" do
    wrong_keys = TaxMigration::LegacyBankDecryptor.new(primary_keys: [ "another-synthetic-key-0002" ],
      key_derivation_salt: "another-synthetic-salt-0002")
    snapshot = changed(TaxMigrationFixture.build(large_documents: false), decryptor: wrong_keys)

    expect { runner(snapshot, enqueue_scans: false).run! }.to raise_error(TaxMigration::DecryptionFailed) do |error|
      expect(error.message).to eq("clients legacy row 1 failed: A legacy bank value could not be decrypted with the legacy keys")
      expect(error.cause).to be_nil
    end
  end

  it "matches string legacy IDs in parity, and re-reads a document a scan promoted mid-check" do
    snapshot = changed(TaxMigrationFixture.build(large_documents: false),
      client_service_types: ->(row) { row.merge("client_id" => row["client_id"].to_s, "service_type_id" => row["service_type_id"].to_s) })
    runner(snapshot, enqueue_scans: false).run!
    storage = TaxDocumentStorage.new

    result = tax_system do
      parity = TaxMigration::Parity.new(source: snapshot.source, objects: snapshot.objects, organization: organization,
        storage: storage)
      original = parity.method(:stored_sha256)
      promoted = false
      allow(parity).to receive(:stored_sha256) do |document|
        unless promoted || document.legacy_source_id != "1"
          promoted = true
          # A scan finishes between loading the row and reading its file.
          vault_key = TaxDocumentStorage.key_for(TaxDocumentStorage::VAULT_PREFIX, organization_id: organization.id,
            tax_return_id: document.tax_return_id, filename: document.filename)
          storage.promote!(document.quarantine_key, vault_key, content_type: document.content_type,
            checksum: document.checksum_sha256, byte_size: document.byte_size)
          storage.delete(document.quarantine_key)
          TaxReturnDocument.where(id: document.id)
            .update_all(scan_status: "clean", scanned_at: Time.current, storage_key: vault_key, quarantine_key: nil)
        end
        original.call(document)
      end
      parity.call
    end
    expect(result.tables["client_service_types"]).to eq("source" => 3, "migrated" => 3, "excluded" => 0)
    expect(result.documents).to eq("source" => 6, "verified" => 6, "mismatched" => 0)

    # A genuinely missing object is still a failure.
    missing = tax_system { TaxReturnDocument.for_organization(organization).find_by!(legacy_source_id: "2") }
    storage.delete(missing.quarantine_key)
    after = tax_system do
      TaxMigration::Parity.new(source: snapshot.source, objects: snapshot.objects, organization: organization, storage: storage).call
    end
    expect(after.documents).to eq("source" => 6, "verified" => 5, "mismatched" => 1)
  end

  it "refuses inactive organizations, other source adapters and unsaved operators" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    organization.update!(status: "inactive")
    expect { runner(snapshot).run! }.to raise_error(TaxMigration::Refused, /active destination/)
    organization.update!(status: "active")
    expect do
      described_class.new(organization: organization, operator: operator, source: snapshot.source.rows("clients"),
        objects: snapshot.objects, bank_decryptor: snapshot.decryptor).run!
    end.to raise_error(TaxMigration::Refused, /TaxMigration::Source/)
    expect do
      described_class.new(organization: organization, operator: User.new, source: snapshot.source, objects: snapshot.objects,
        bank_decryptor: snapshot.decryptor).run!
    end.to raise_error(TaxMigration::Refused, /operator/)
    expect(row_counts.values).to all(eq(0))
  end

  it "never changes the legacy snapshot it reads" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    before = Marshal.dump(TaxMigration::Source::TABLES.to_h { |table| [ table, snapshot.source.rows(table) ] })
    runner(snapshot, enqueue_scans: false).run!

    expect(Marshal.dump(TaxMigration::Source::TABLES.to_h { |table| [ table, snapshot.source.rows(table) ] })).to eq(before)
    expect { snapshot.source.rows("clients").first["first_name"] << "x" }.to raise_error(FrozenError)
    expect { snapshot.source.rows("tax_returns").first["fee_line_items"] << {} }.to raise_error(FrozenError)
    expect(TaxMigration::Source.instance_methods(false)).to contain_exactly(:rows, :find, :count, :table?)
    expect(TaxMigration::ObjectSource.instance_methods(false)).to contain_exactly(:byte_size, :each_chunk)
  end

  it "refuses a snapshot with unmapped enum values before writing anything, naming every column by count only" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    broken = changed(snapshot,
      clients: ->(row) { row["id"] == 2 ? row.merge("filing_status" => "separated") : row },
      daily_tasks: ->(row) { row["id"] == 1 ? row.merge("priority" => "someday") : row },
      # Legacy Tax allowed an amount on a return with no refund or tax due; Payroll's check doesn't.
      tax_returns: ->(row) { row["id"] == 1 ? row.merge("tax_outcome_status" => "unknown", "tax_outcome_amount_cents" => 98_765) : row })
    enforce_as_runtime_role!

    expect { runner(broken, enqueue_scans: false).run! }.to raise_error(TaxMigration::Refused) do |error|
      expect(error.message).to eq("Tax migration refused: unmapped legacy values in clients.filing_status (affected rows: 1), " \
        "daily_tasks.priority (affected rows: 1), tax_returns.tax_outcome_amount_cents (affected rows: 1)")
      expect(TaxMigration::RehearsalRunner.safe_message(error)).to eq(error.message)
    end
    expect(row_counts.values).to all(eq(0))
    expect(stored_files).to be_empty
  end

  it "reports a malformed source value by table and ID, never echoing it" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    rows = snapshot.source.rows("tax_returns").map(&:dup)
    rows[1] = rows[1].merge("base_fee_cents" => "12abc-sample")
    tables = (TaxMigration::Source::TABLES.to_h { |table| [ table, snapshot.source.rows(table) ] }).merge("tax_returns" => rows)
    broken = TaxMigrationFixture::Snapshot.new(TaxMigration::MemorySource.new(tables), snapshot.objects, snapshot.decryptor)

    expect { runner(broken, enqueue_scans: false).run! }.to raise_error(TaxMigration::RecordFailed) do |error|
      expect(error.message).to eq("tax_returns legacy row 2 failed: ArgumentError")
      expect(error.cause).to be_nil
    end
  end

  it "reports a failing legacy row by table, ID and constraint, never by value" do
    snapshot = TaxMigrationFixture.build(large_documents: false)
    rows = snapshot.source.rows("tax_returns").map(&:dup)
    rows[0] = rows[0].merge("drt_confirmation" => "DRT-#{'9' * 120}")
    tables = (TaxMigration::Source::TABLES.to_h { |table| [ table, snapshot.source.rows(table) ] }).merge("tax_returns" => rows)
    broken = TaxMigrationFixture::Snapshot.new(TaxMigration::MemorySource.new(tables), snapshot.objects, snapshot.decryptor)

    expect { runner(broken, enqueue_scans: false).run! }.to raise_error(TaxMigration::RecordFailed) do |error|
      expect(error.message).to eq("tax_returns legacy row 1 failed: constraint tax_returns_drt_confirmation_length")
      expect(error.cause).to be_nil
    end
  end
end
