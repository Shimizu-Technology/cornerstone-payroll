# frozen_string_literal: true

require "rails_helper"

# p5.01 (#897): retained wage and time evidence restores intact from what
# Payroll stores, an authorized records owner finds and opens it with its
# source revisions, statements, receipts and audit links, and an active hold
# blocks expiration until it is released with a reason.
RSpec.describe "Retained workforce evidence (p5.01)" do
  include WorkforceEvidenceHelpers

  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(name: "Retained Evidence Demo", organization: organization) }
  let(:owner) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_p501_owner") }
  let(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_p501_manager") }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test") }
  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15),
      pay_date: Date.new(2026, 11, 20), status: "draft")
  end
  let!(:snapshot) { retained_workforce_evidence!(company: company, owner: owner, employee: ana, pay_period: pay_period) }
  let(:restorer) { Timekeeping::Retirement::WorkforceEvidenceRestorer.new(company: company) }
  let(:search) { Timekeeping::Retirement::WorkforceEvidenceSearch.new(company: company) }

  def in_company(&)
    TenantScope.with_company(company.id, &)
  end

  def record(type, source_id)
    in_company { ExternalWorkforceSnapshotRecord.find_by!(company_id: company.id, record_type: type, source_id: source_id) }
  end

  describe Timekeeping::Retirement::WorkforceEvidenceRestorer do
    it "restores every original record, revision, statement, receipt and audit link intact without the legacy service" do
      expect(TimeTracking::Client).not_to receive(:new)

      report = restorer.restore(snapshot_id: snapshot.id)

      expect(report).to include("intact" => true, "failed_sections" => [], "legacy_service_calls" => 0, "snapshot_status" => "verified")
      sections = report.fetch("sections")
      expect(sections.fetch("original_records")).to include("record_total" => 10, "intact" => true, "manifest_sha256_matches" => true)
      expect(sections.dig("original_records", "bundle_sha256", "computed")).to eq(snapshot.bundle_sha256)
      expect(sections.fetch("wage_and_time").fetch("record_counts")).to eq("payroll_batch_entry" => 1, "time_entry" => 1)
      expect(sections.fetch("source_revisions")).to include("revisions" => 2, "linked" => 2, "unlinked" => 0, "intact" => true)
      expect(sections.fetch("statements")).to include("intact" => true, "foreign_pay_period_refs" => 0)
      expect(sections.dig("statements", "total")).to be_positive
      expect(sections.fetch("receipts")).to include("intact" => true)
      expect(sections.fetch("audit_links")).to include("identity_mappings" => 1, "identity_mappings_unresolved" => 0,
        "snapshot_audit_recorded" => true, "intact" => true)
      expect(report.fetch("digest_sha256")).to match(/\A[0-9a-f]{64}\z/)
      expect(restorer.restore!(snapshot_id: snapshot.id).fetch("digest_sha256")).to eq(report.fetch("digest_sha256"))
    end

    it "fails closed on a changed or re-serialized record and on a revision that lost its time entry" do
      original = record("time_entry", "501")
      changed = ExternalWorkforceSnapshotRecord.new(original.attributes.except("id").merge("canonical_payload" => original.canonical_payload.sub("8.00", "9.00")))
      pretty = JSON.pretty_generate(original.payload)
      reformatted = ExternalWorkforceSnapshotRecord.new(original.attributes.except("id").merge(
        "canonical_payload" => pretty, "payload_sha256" => Digest::SHA256.hexdigest(pretty), "payload_bytesize" => pretty.bytesize
      ))
      expect(restorer.record_problem(changed)).to eq("checksum_mismatch")
      expect(restorer.record_problem(reformatted)).to eq("not_canonical")
      expect(restorer.record_problem(original)).to be_nil

      allow(ExternalWorkforceHistory::SnapshotVerifier).to receive(:new).and_wrap_original do |method|
        method.call.tap do |verifier|
          allow(verifier).to receive(:check).and_wrap_original do |check, *args|
            check.call(*args).merge(verified: false, record_failures: [ { record_id: original.id, record_type: "time_entry", problem: "checksum_mismatch" } ])
          end
        end
      end
      report = restorer.restore(snapshot_id: snapshot.id)
      expect(report).to include("intact" => false, "failed_sections" => [ "original_records" ])
      expect { restorer.restore!(snapshot_id: snapshot.id) }.to raise_error(ExternalWorkforceHistory::Error) { |error|
        expect(error.code).to eq("evidence_not_intact")
        expect(error.status).to eq(:conflict)
      }
    end

    it "compares a retained bundle on disk record for record with the stored snapshot, and refuses a tampered one" do
      Dir.mktmpdir("p501-bundle") do |dir|
        in_company do
          records = ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id).order(:id).map do |row|
            bundle_record(row.record_type, row.payload)
          end
          write_bundle(dir, records: records, snapshot_key: snapshot.snapshot_key, chunk_size: 50,
            overrides: snapshot.manifest.slice("exported_at"))
        end
        restored = restorer.restore_bundle(reader: ExternalWorkforceHistory::BundleReader.new(dir))
        expect(restored).to include("snapshot_id" => snapshot.id, "record_total" => 10, "intact" => true)
        expect(restored.fetch("checks").values).to all(be(true))

        chunk = File.join(dir, "chunk-0000.json")
        File.write(chunk, File.read(chunk).sub("Front desk", "Back office"))
        refused = restorer.restore_bundle(reader: ExternalWorkforceHistory::BundleReader.new(dir))
        expect(refused).to eq("intact" => false, "refused_with" => "payload_checksum_mismatch")
      end
    end
  end

  describe Timekeeping::Retirement::WorkforceEvidenceSearch do
    it "finds evidence by worker and work date, by pay period, and by type and source ID" do
      entry = record("time_entry", "501")

      by_worker = search.search(actor: owner, filters: { employee_id: ana.id, work_from: "2026-11-03", work_through: "2026-11-03" })
      expect(by_worker[:records].pluck(:record_type)).to include("time_entry", "time_entry_revision", "payroll_batch_entry")
      expect(by_worker[:records].pluck(:id)).to include(entry.id)
      expect(by_worker).to include(payment_authority: false, read_only_evidence: true)

      by_period = search.search(actor: owner, filters: { employee_id: ana.id, pay_period_id: pay_period.id })
      expect(by_period[:filters]).to include(work_from: "2026-11-01", work_through: "2026-11-15", pay_period_id: pay_period.id)
      expect(by_period[:records].pluck(:id)).to include(entry.id)
      expect(by_period[:statements].pluck(:record_kind)).to include("original_statement")

      by_id = search.search(actor: owner, filters: { record_type: "time_entry_revision", source_id: "902" })
      expect(by_id[:records].sole).to include(record_type: "time_entry_revision", source_id: "902", verified: true)

      outside = search.search(actor: owner, filters: { employee_id: ana.id, work_from: "2026-12-01", work_through: "2026-12-31" })
      expect(outside[:records]).to be_empty
      expect(in_company { AuditLog.where(action: "external_workforce_history#evidence_searched").count }).to eq(4)
    end

    it "opens the original record with its revisions, worker, receipts and audit trail, and audits the retrieval" do
      entry = record("time_entry", "501")
      opened = search.retrieve(actor: owner, record_id: entry.id)

      expect(opened[:record]).to include(id: entry.id, verified: true, canonical_payload: entry.canonical_payload,
        computed_sha256: entry.payload_sha256)
      expect(opened.dig(:source_revisions, :revisions).pluck(:source_id)).to eq(%w[901 902])
      expect(opened[:worker]).to include(source_worker_id: "11", disposition: "matched", employee_id: ana.id)
      expect(opened[:audit_trail].pluck(:action)).to include("external_workforce_history#snapshot_verified")
      expect(opened[:holds]).to eq([])

      revision = search.retrieve(actor: owner, record_id: record("time_entry_revision", "901").id)
      expect(revision[:source_revisions]).to include(recorded_deletion: false)
      expect(revision.dig(:source_revisions, :time_entry, :id)).to eq(entry.id)

      statement = in_company { ExternalWorkforceStatementRecord.where(company_id: company.id, record_kind: "original_statement").sole }
      from_statement = search.retrieve(actor: owner, record_id: statement.snapshot_record_id)
      expect(from_statement[:statements].pluck(:id)).to eq([ statement.id ])
      expect(in_company { AuditLog.where(action: "external_workforce_history#evidence_retrieved", record_id: entry.id).count }).to eq(1)
    end

    it "refuses a records request from anyone but an authorized records owner of this company" do
      entry = record("time_entry", "501")
      other_company = aire_demo_company(name: "Elsewhere Demo")
      outsider = create(:user, role: :org_admin, organization: other_company.organization, company: other_company, clerk_id: "user_p501_out")

      [ manager, outsider ].each do |user|
        expect { search.retrieve(actor: user, record_id: entry.id) }.to raise_error(ExternalWorkforceHistory::Error) { |error|
          expect(error.code).to eq("records_owner_required")
          expect(error.status).to eq(:forbidden)
        }
        expect { search.search(actor: user, filters: {}) }.to raise_error(ExternalWorkforceHistory::Error, /records owner/)
      end
      User.where(id: owner.id).update_all(active: false)
      expect { search.retrieve(actor: owner, record_id: entry.id) }.to raise_error(ExternalWorkforceHistory::Error, /records owner/)

      other_admin = create(:user, role: :org_admin, organization: other_company.organization, company: other_company, clerk_id: "user_p501_oa")
      elsewhere = Timekeeping::Retirement::WorkforceEvidenceSearch.new(company: other_company)
      TenantScope.with_company(other_company.id) do
        expect { elsewhere.retrieve(actor: other_admin, record_id: entry.id) }.to raise_error(ExternalWorkforceHistory::Error, /not found/)
        expect(elsewhere.search(actor: other_admin, filters: { source_id: "501" })[:records]).to be_empty
      end
    end

    it "filters, pages and counts statements and receipts with the records, and never repeats them on a later page" do
      by_entry = search.search(actor: owner, filters: { record_type: "time_entry", source_id: "501" })
      expect(by_entry[:statements]).to be_empty
      by_item = search.search(actor: owner, filters: { record_type: "pay_document_item", source_id: "802" })
      expect(by_item[:statements].pluck(:source_record_id)).to eq([ "pay_document_item:802" ])
      expect(by_item[:total_statements]).to eq(1)
      expect(by_item[:receipts]).to be_empty

      first = search.search(actor: owner, filters: { employee_id: ana.id, pay_period_id: pay_period.id })
      second = search.search(actor: owner, filters: { employee_id: ana.id, pay_period_id: pay_period.id, page: 2 })
      expect(first[:total_statements]).to be_positive
      expect(second[:statements]).to be_empty
      expect(second[:records]).to be_empty
    end

    it "bounds the holds listed on a retrieval and counts them all" do
      retention = Timekeeping::Retirement::WorkforceEvidenceRetention.new(company: company)
      stub_const("#{described_class}::MAX_HOLDS", 2)
      expect_any_instance_of(Timekeeping::Retirement::WorkforceEvidenceRetention).not_to receive(:covering_holds)
      3.times { |index| retention.place_hold!(authorize: ->(_locked) { owner }, scope_kind: "company", reason: "Hold number #{index} for this check") }
      opened = search.retrieve(actor: owner, record_id: record("time_entry", "501").id)
      expect(opened[:holds].size).to eq(2)
      expect(opened[:holds_total]).to eq(3)
    end

    it "audits a refusal to serve a record that no longer matches its checksum" do
      entry = record("time_entry", "501")
      allow_any_instance_of(Timekeeping::Retirement::WorkforceEvidenceRestorer).to receive(:record_problem).and_return("checksum_mismatch")
      expect { search.retrieve(actor: owner, record_id: entry.id) }.to raise_error(ExternalWorkforceHistory::Error) { |error|
        expect(error.code).to eq("evidence_checksum_mismatch")
      }
      refused = in_company { AuditLog.where(action: "external_workforce_history#evidence_retrieval_refused", record_id: entry.id).sole }
      expect(refused).to have_attributes(event_category: "document_access", user_id: owner.id)
      expect(refused.metadata).to include("problem" => "checksum_mismatch")
    end

    it "rejects malformed filters before reading" do
      expect { search.search(actor: owner, filters: { record_type: "payroll_items" }) }.to raise_error(ExternalWorkforceHistory::Error, /record type/)
      expect { search.search(actor: owner, filters: { work_from: "2026-11-15", work_through: "2026-11-01" }) }
        .to raise_error(ExternalWorkforceHistory::Error, /work dates/)
      expect { search.search(actor: owner, filters: { employee_id: "9999999" }) }.to raise_error(ExternalWorkforceHistory::Error, /Employee/)
    end
  end

  describe Timekeeping::Retirement::WorkforceEvidenceRetention do
    let(:authorize) { ->(_locked) { owner } }
    let(:now) { Time.current }
    let(:retention) { described_class.new(company: company, now: now) }
    let(:past_retention) { described_class.new(company: company, now: snapshot.completed_at + described_class::RETENTION_PERIOD + 1.day) }

    it "keeps evidence inside its retention period" do
      expect(retention.status(snapshot_id: snapshot.id)).to include(past_retention: false, expirable: false, covering_hold_ids: [])
      expect { retention.expire!(authorize: authorize, snapshot_id: snapshot.id) }
        .to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("retention_not_elapsed") }
    end

    it "lets an active hold block expiration unconditionally, and a reasoned release allow it" do
      hold = past_retention.place_hold!(authorize: authorize, scope_kind: "company", reason: "Wage claim filed with GDOL, case 2026-114")
      expect(hold).to include(active: true, scope_kind: "company", placed_by: owner.name)
      expect(past_retention.status(snapshot_id: snapshot.id)).to include(past_retention: true, expirable: false, covering_hold_ids: [ hold[:id] ])
      expect { past_retention.expire!(authorize: authorize, snapshot_id: snapshot.id) }.to raise_error(ExternalWorkforceHistory::Error) { |error|
        expect(error.code).to eq("evidence_on_hold")
        expect(error.details).to eq(hold_ids: [ hold[:id] ])
      }
      expect(search.retrieve(actor: owner, record_id: record("time_entry", "501").id)[:holds].pluck(:id)).to eq([ hold[:id] ])

      released = past_retention.release_hold!(authorize: authorize, hold_id: hold[:id], reason: "GDOL case 2026-114 closed and appeal window ended")
      expect(released).to include(active: false, released_by: owner.name)
      expect { past_retention.release_hold!(authorize: authorize, hold_id: hold[:id], reason: "Releasing a second time here") }
        .to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("hold_already_released") }

      cleared = past_retention.expire!(authorize: authorize, snapshot_id: snapshot.id)
      expect(cleared).to include(snapshot_id: snapshot.id, deleted: false)
      actions = in_company { AuditLog.where(company_id: company.id).where("action LIKE ?", "%evidence_%").order(:id).pluck(:action) }
      expect(actions).to eq(%w[external_workforce_history#evidence_hold_placed external_workforce_history#evidence_retrieved
        external_workforce_history#evidence_hold_released external_workforce_history#evidence_expiration_cleared])
      expect(in_company { ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id).count }).to eq(10)
    end

    it "holds a snapshot by worker, by work dates and by snapshot, and leaves an unrelated scope alone" do
      other = create(:employee, company: company, first_name: "Ben", last_name: "Unrelated")
      covering = [
        { scope_kind: "snapshot", snapshot_id: snapshot.id },
        { scope_kind: "employee", employee_id: ana.id },
        { scope_kind: "employee", employee_id: ana.id, covers_from: "2026-11-01", covers_through: "2026-11-30" },
        { scope_kind: "date_range", covers_from: "2026-11-03", covers_through: "2026-11-03" }
      ]
      covering.each do |scope|
        ActiveRecord::Base.transaction(requires_new: true) do
          hold = past_retention.place_hold!(authorize: authorize, reason: "Litigation hold for the November period", **scope)
          expect(past_retention.covering_holds(snapshot).map(&:id)).to eq([ hold[:id] ]), scope.inspect
          raise ActiveRecord::Rollback
        end
      end
      [ { scope_kind: "employee", employee_id: other.id }, { scope_kind: "date_range", covers_from: "2025-01-01", covers_through: "2025-01-31" } ]
        .each do |scope|
          ActiveRecord::Base.transaction(requires_new: true) do
            past_retention.place_hold!(authorize: authorize, reason: "Unrelated hold that covers nothing here", **scope)
            expect(past_retention.covering_holds(snapshot)).to be_empty
            raise ActiveRecord::Rollback
          end
        end
    end

    it "refuses a hold from a non-owner, without a reason, or with a scope from another company" do
      expect { retention.place_hold!(authorize: ->(_locked) { manager }, scope_kind: "company", reason: "A reason that is long enough") }
        .to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("records_owner_required") }
      expect { retention.place_hold!(authorize: authorize, scope_kind: "company", reason: "short") }
        .to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("hold_invalid") }
      expect { retention.place_hold!(authorize: authorize, scope_kind: "everything", reason: "A reason that is long enough") }
        .to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("hold_invalid") }
      expect { retention.place_hold!(authorize: authorize, scope_kind: "date_range", covers_from: "2026-11-30", covers_through: "2026-11-01", reason: "A reason that is long enough") }
        .to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("hold_dates_invalid") }
      stranger = TenantScope.as_system(reason: "Fixture") { create(:employee, company: aire_demo_company(name: "Stranger Co")) }
      expect { retention.place_hold!(authorize: authorize, scope_kind: "employee", employee_id: stranger.id, reason: "A reason that is long enough") }
        .to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("employee_not_found") }
      expect(in_company { ExternalWorkforceEvidenceHold.count }).to eq(0)
    end

    it "keeps holds in the database: no delete, no truncate, no change but one release" do
      hold = retention.place_hold!(authorize: authorize, scope_kind: "company", reason: "Retention hold for the 2026 audit")
      in_company do
        expect { ActiveRecord::Base.transaction(requires_new: true) { ExternalWorkforceEvidenceHold.where(id: hold[:id]).delete_all } }
          .to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
        expect { ActiveRecord::Base.transaction(requires_new: true) { ExternalWorkforceEvidenceHold.where(id: hold[:id]).update_all(reason: "Rewritten reason text") } }
          .to raise_error(ActiveRecord::StatementInvalid, /can only be released/)
        # Even a release that rewrites the reason is refused.
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ExternalWorkforceEvidenceHold.where(id: hold[:id]).update_all(reason: "Rewritten reason text", released_at: Time.current,
              released_by_user_id: owner.id, release_reason: "A complete release reason")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /immutable/)
        # PostgreSQL itself, not only the model: no write but the one complete release.
        expect { ActiveRecord::Base.transaction(requires_new: true) { ExternalWorkforceEvidenceHold.where(id: hold[:id]).update_all(updated_at: 1.minute.from_now) } }
          .to raise_error(ActiveRecord::StatementInvalid, /can only be released/)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ExternalWorkforceEvidenceHold.where(id: hold[:id]).update_all(released_at: Time.current, released_by_user_id: owner.id)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /can only be released/)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute(<<~SQL)
              INSERT INTO external_workforce_evidence_holds (company_id, scope_kind, reason, placed_by_user_id, placed_at,
                released_at, released_by_user_id, created_at, updated_at)
              VALUES (#{company.id}, 'company', 'Inserted already released', #{owner.id}, now(), now(), #{owner.id}, now(), now())
            SQL
          end
        end.to raise_error(ActiveRecord::CheckViolation, /ext_wf_evidence_holds_release_check/)
        expect(ExternalWorkforceEvidenceHold.find(hold[:id])).to have_attributes(released_at: nil, reason: "Retention hold for the 2026 audit")
        expect { ActiveRecord::Base.transaction(requires_new: true) { ActiveRecord::Base.connection.execute("TRUNCATE external_workforce_evidence_holds") } }
          .to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
        expect { ActiveRecord::Base.transaction(requires_new: true) { ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id).delete_all } }
          .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      end
      retention.release_hold!(authorize: authorize, hold_id: hold[:id], reason: "The 2026 audit closed without findings")
      in_company do
        expect { ActiveRecord::Base.transaction(requires_new: true) { ExternalWorkforceEvidenceHold.where(id: hold[:id]).update_all(released_at: nil) } }
          .to raise_error(ActiveRecord::StatementInvalid, /released workforce evidence hold cannot change/)
        expect(ExternalWorkforceEvidenceHold.find(hold[:id])).to be_readonly
      end
    end
  end

  describe Timekeeping::Retirement::WorkforceEvidenceGate do
    let(:real_company) { create(:company, organization: organization, name: "Live Client Co") }

    it "stays closed unless the flag is exactly true, and opens in production only for demos or a validated rehearsal" do
      expect(described_class.enabled?(company, env: {})).to be(false)
      expect(described_class.enabled?(company, env: { described_class::FLAG => "1" })).to be(false)
      expect(described_class.enabled?(company, env: { described_class::FLAG => "true" })).to be(true)
      expect(described_class.enabled?(real_company, env: { described_class::FLAG => "true" })).to be(true)

      allow(Rails.env).to receive(:production?).and_return(true)
      expect(described_class.enabled?(real_company, env: { described_class::FLAG => "true" })).to be(false)
      expect(described_class.enabled?(real_company, env: { described_class::FLAG => "true", "DEPLOYMENT_ENV" => "staging" })).to be(false)
      expect(described_class.enabled?(company, env: { described_class::FLAG => "true" })).to be(true)
      expect(described_class.enabled?(company, env: {})).to be(false)
    end
  end
end
