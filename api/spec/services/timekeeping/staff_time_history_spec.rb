# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::StaffTimeHistory do
  let(:organization) { create(:organization) }
  let(:company) { demo_company_for(organization, "sth-svc") }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }
  let(:employee) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company, first_name: "Ana", last_name: "Cruz") } }

  before { refresh_practice_choices!(company) }

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def items(kind = nil)
    in_company do
      scope = TimekeepingHistoryReconciliationItem.where(company_id: company.id)
      scope = scope.where(kind: kind) if kind
      scope.order(:id).to_a
    end
  end

  def current_revision(entry_id)
    in_company { described_class.current_revisions(company).find_by(source_entry_id: entry_id) }
  end

  describe "a complete import" do
    let(:export_row) do
      { "public_id" => "exp-1", "export_type" => "payroll_hours_pdf", "checksum" => "a" * 64, "state" => "active",
        "readiness_status" => "complete", "protects_entries" => true, "start_date" => "2026-03-01", "end_date" => "2026-03-15",
        "generated_at" => "2026-03-16T09:00:00+10:00", "entry_ids" => [ 1, 2, 99 ], "summary" => { "total_hours" => 6.5 } }
    end
    let(:chunks) do
      [
        history_chunk("tax-hist-1", 0,
          entries: [
            history_entry(1, "tax_return_id" => 700),
            # Split across Internal – Cornerstone and an unmapped client; the splits add to the recorded time.
            history_entry(2, "hours" => 4.0, "client_id" => nil, "category_id" => nil, "task_id" => nil, "allocations" => [
              { "id" => 11, "position" => 0, "hours" => 1.5, "client_id" => 1, "category_id" => 11 },
              { "id" => 12, "position" => 1, "hours" => 2.5, "client_id" => 77, "category_id" => 10, "task_id" => 20 }
            ])
          ],
          exports: [ export_row ],
          practice_references: [
            { "kind" => "tax_return", "id" => 700, "entry_id" => 1, "label" => "2025 1040 · Alpha Co" },
            { "kind" => "operation_task", "id" => 900, "entry_id" => 2, "client_id" => 2, "label" => "Payroll cycle · March" }
          ]),
        history_chunk("tax-hist-1", 1,
          entries: [
            # Duration-only, pending, from a staff member Tax now lists as a client.
            history_entry(3, "user_id" => 502, "clock_in_at" => nil, "clock_out_at" => nil, "hours" => 1.25, "approval_status" => "pending",
                             "entry_method" => "manual", "period_type" => "quarter", "period_start" => "2026-01-01"),
            history_entry(4, "approval_status" => "denied", "overtime_status" => "denied", "hours" => 0.75),
            # Unassigned, and splits that don't add up to the recorded time.
            history_entry(5, "client_id" => nil, "category_id" => nil, "task_id" => nil, "approval_status" => nil),
            history_entry(6, "hours" => 3.0, "allocations" => [ { "id" => 13, "hours" => 2.0, "client_id" => 2 } ])
          ],
          practice_references: [ { "kind" => "tax_return", "id" => 701, "entry_id" => 404 } ])
      ]
    end

    it "stages every entry, split, export and practice reference and reconciles them against the manifest and mappings" do
      link_tax_staff!(company, 501, employee: employee, actor: admin)
      manifest, = history_export(chunks, export_id: "tax-hist-1")
      pay_rows_before = in_company { [ DailyTimeRecord.count, TimekeepingShift.count, TimekeepingTimeOnlyEntry.count ] }

      import = import_history!(company, admin, manifest, chunks)

      expect(import).to have_attributes(status: "completed", next_chunk: 2, failed_attempts: 0)
      expect(import.counts).to include("entries" => 6, "allocations" => 3, "exports" => 1, "practice_references" => 3,
                                       "recorded_minutes" => 150 + 240 + 75 + 45 + 150 + 180, "new_entries" => 6)

      summary = in_company { Timekeeping::StaffTimeHistory::Reconciliation.new(company: company).summary }
      expect(summary["totals"]).to include("entries" => 6, "revisions" => 6, "held_revisions" => 0, "allocations" => 3,
                                           "duration_only_entries" => 1, "unassigned_entries" => 1, "exports" => 1, "practice_references" => 3)
      expect(summary["review_states"]).to contain_exactly(
        { "value" => "approved", "entries" => 3, "minutes" => 570 }, { "value" => "denied", "entries" => 1, "minutes" => 45 },
        { "value" => "none", "entries" => 1, "minutes" => 150 }, { "value" => "pending", "entries" => 1, "minutes" => 75 }
      )
      ana = summary["by_worker"].find { |row| row["tax_user_id"] == 501 }
      expect(ana).to include("entries" => 5, "minutes" => 765, "mapping" => { "disposition" => "employee", "employee_name" => "Ana Cruz" })
      by_client = summary["by_client"].to_h { |row| [ row["client_source_id"], row["minutes"] ] }
      # Entry 2's minutes follow its splits; entry 6's split carries 120 of its 180.
      expect(by_client).to include(1 => 90, 77 => 150, nil => 150)
      expect(summary["by_client"].find { |row| row["client_source_id"] == 1 }).to include("name" => "Internal – Cornerstone", "internal" => true)

      expect(items.map { |item| [ item.kind, item.subject_key, item.status ] }).to contain_exactly(
        [ "unmapped_staff", "tax_user:502", "open" ], [ "staff_role_changed", "tax_user:502", "open" ],
        [ "unmapped_client", "client:77", "open" ], [ "unassigned_time", "entry:5", "open" ],
        [ "split_mismatch", "entry:6", "open" ], [ "orphan_reference", "tax_return:701:entry:404", "open" ],
        [ "export_entry_missing", "export:exp-1", "open" ]
      )
      expect(items("export_entry_missing").first.detail).to include("missing_entry_ids" => [ 99 ])
      expect(items("split_mismatch").first.detail).to eq("recorded_minutes" => 180, "split_minutes" => 120)

      # Staged as evidence only: nothing became approved, billable or payable time.
      expect(in_company { [ DailyTimeRecord.count, TimekeepingShift.count, TimekeepingTimeOnlyEntry.count ] }).to eq(pay_rows_before)
      revision = current_revision(4)
      expect(revision).to have_attributes(approval_status: "denied", overtime_status: "denied", recorded_minutes: 45)
      expect(current_revision(3)).to have_attributes(staff_role: "client", period_type: "quarter", period_start: Date.new(2026, 1, 1))
    end

    it "records a count mismatch when the manifest promises more than arrived" do
      manifest, = history_export(chunks, export_id: "tax-hist-1", expected: { "entries" => 7, "by_approval_status" => { "approved" => 4 } })
      import_history!(company, admin, manifest, chunks)

      expect(items("count_mismatch").map { |item| item.detail.slice("count", "expected", "received") }).to contain_exactly(
        { "count" => "entries", "expected" => 7, "received" => 6 },
        { "count" => "approved entries", "expected" => 4, "received" => 3 },
        { "count" => "denied entries", "expected" => 0, "received" => 1 },
        { "count" => "pending entries", "expected" => 0, "received" => 1 },
        { "count" => "unreviewed entries", "expected" => 0, "received" => 1 }
      )
    end

    it "opens historical references in the matching Tax practice path" do
      import_history!(company, admin, *history_export(chunks, export_id: "tax-hist-1"))
      allow(TaxStaffAccess::EntranceUrl).to receive(:resolve).and_return("https://tax.example.com/staff/sign-in")
      presenter = Timekeeping::StaffTimeHistory::Presenter.new(company: company)

      first = in_company { presenter.entry(1) }
      second = in_company { presenter.entry(2) }

      expect(first["practice_references"].sole).to include("kind" => "tax_return", "practice_path" => "/admin/returns/700",
                                                            "practice_url" => "https://tax.example.com/admin/returns/700")
      expect(second["practice_references"].sole).to include("kind" => "operation_task", "practice_path" => "/admin/clients/2",
                                                             "practice_url" => "https://tax.example.com/admin/clients/2")
      expect(first["exports"].sole).to include("public_id" => "exp-1", "tax_checksum" => "a" * 64, "protects_entries" => true)
      expect(in_company { presenter.workspace["practice_link_available"] }).to be(true)
    end
  end

  describe "an interrupted import" do
    let(:chunks) do
      [
        history_chunk("tax-hist-retry", 0, entries: [ history_entry(1), history_entry(2) ]),
        history_chunk("tax-hist-retry", 1, entries: [ history_entry(3), history_entry(4) ]),
        history_chunk("tax-hist-retry", 2, entries: [ history_entry(5) ])
      ]
    end
    let(:manifest) { history_export(chunks, export_id: "tax-hist-retry").first }

    it "saves nothing from a failed chunk, resumes at the cursor and never duplicates a row on retry" do
      importer = history_importer(company, admin)
      import = in_company { importer.start!(manifest: manifest) }
      in_company { importer.apply_chunk!(import_id: import.id, index: 0, chunk: chunks[0]) }

      call_count = 0
      allow(TimekeepingHistoryEntryRevision).to receive(:create!).and_wrap_original do |original, *args, **kwargs|
        call_count += 1
        raise ActiveRecord::ConnectionFailed, "connection lost" if call_count == 2

        original.call(*args, **kwargs)
      end
      expect { in_company { importer.apply_chunk!(import_id: import.id, index: 1, chunk: chunks[1]) } }
        .to raise_error(ActiveRecord::ConnectionFailed)
      allow(TimekeepingHistoryEntryRevision).to receive(:create!).and_call_original

      import.reload
      expect(import).to have_attributes(status: "in_progress", next_chunk: 1, failed_attempts: 1, last_error_code: "unexpected")
      expect(in_company { TimekeepingHistoryEntryRevision.where(company_id: company.id).pluck(:source_entry_id) }).to contain_exactly(1, 2)

      # The start and the first chunk sent again change nothing.
      expect(in_company { importer.start!(manifest: manifest) }.id).to eq(import.id)
      replay = in_company { importer.apply_chunk!(import_id: import.id, index: 0, chunk: chunks[0]) }
      expect(replay).to have_attributes(applied: false, completed: false)

      # A chunk past the cursor is refused with where to resume.
      expect { in_company { importer.apply_chunk!(import_id: import.id, index: 2, chunk: chunks[2]) } }
        .to raise_error(Timekeeping::StaffTimeHistory::ConflictError) { |error| expect(error.details).to eq(next_chunk: 1) }

      in_company do
        importer.apply_chunk!(import_id: import.id, index: 1, chunk: chunks[1])
        importer.apply_chunk!(import_id: import.id, index: 2, chunk: chunks[2])
      end

      import.reload
      expect(import).to have_attributes(status: "completed", next_chunk: 3, last_error_code: nil)
      expect(import.counts).to include("entries" => 5, "new_entries" => 5)
      expect(in_company { TimekeepingHistoryEntryRevision.where(company_id: company.id).group(:source_entry_id).count.values.uniq }).to eq([ 1 ])
      expect(items("count_mismatch")).to be_empty
      # The failed attempt is still on record.
      expect(import.failed_attempts).to eq(1)
    end

    it "refuses a chunk whose contents changed or don't match the manifest" do
      importer = history_importer(company, admin)
      import = in_company { importer.start!(manifest: manifest) }
      in_company { importer.apply_chunk!(import_id: import.id, index: 0, chunk: chunks[0]) }

      changed = chunks[0].deep_dup.tap { |chunk| chunk["entries"][0]["hours"] = 9.0 }
      expect { in_company { importer.apply_chunk!(import_id: import.id, index: 0, chunk: changed) } }
        .to raise_error(Timekeeping::StaffTimeHistory::ConflictError, /already imported with different contents/)
      damaged = chunks[1].deep_dup.tap { |chunk| chunk["entries"][0]["hours"] = 9.0 }
      expect { in_company { importer.apply_chunk!(import_id: import.id, index: 1, chunk: damaged) } }
        .to raise_error(Timekeeping::StaffTimeHistory::ValidationError, /doesn't match the export's checksum/)
      expect(import.reload.next_chunk).to eq(1)
    end

    it "refuses a changed manifest under the same export id and a second import while one is unfinished" do
      importer = history_importer(company, admin)
      import = in_company { importer.start!(manifest: manifest) }

      expect { in_company { importer.start!(manifest: manifest.merge("generated_at" => "2026-12-08T00:00:00Z")) } }
        .to raise_error(Timekeeping::StaffTimeHistory::ConflictError, /different contents/)
      other, = history_export([ history_chunk("tax-hist-other", 0, entries: [ history_entry(9) ]) ], export_id: "tax-hist-other")
      expect { in_company { importer.start!(manifest: other) } }
        .to raise_error(Timekeeping::StaffTimeHistory::ConflictError) { |error| expect(error.details).to eq(import_id: import.id, export_id: "tax-hist-retry") }
    end

    it "lets an authorized person stop an unfinished import so a new export can start, keeping what it applied" do
      importer = history_importer(company, admin)
      import = in_company { importer.start!(manifest: manifest) }
      in_company { importer.apply_chunk!(import_id: import.id, index: 0, chunk: chunks[0]) }

      expect { in_company { importer.stop!(import_id: import.id, reason: " ") } }
        .to raise_error(Timekeeping::StaffTimeHistory::ValidationError, /Say why/)
      in_company { importer.stop!(import_id: import.id, reason: "Tax regenerated a damaged export") }

      expect(import.reload).to have_attributes(status: "stopped", stopped_by_user_id: admin.id, stop_reason: "Tax regenerated a damaged export", next_chunk: 1)
      expect { in_company { importer.apply_chunk!(import_id: import.id, index: 1, chunk: chunks[1]) } }
        .to raise_error(Timekeeping::StaffTimeHistory::ConflictError, /was stopped/)
      expect { in_company { importer.stop!(import_id: import.id, reason: "again") } }
        .to raise_error(Timekeeping::StaffTimeHistory::ConflictError, /Only an unfinished import/)

      replacement = history_export([ history_chunk("tax-hist-retry-2", 0, entries: [ history_entry(1), history_entry(3) ]) ], export_id: "tax-hist-retry-2")
      fresh = import_history!(company, admin, *replacement)
      expect(fresh).to have_attributes(status: "completed")
      expect(fresh.counts).to include("unchanged_revisions" => 1, "new_entries" => 1)
      expect(in_company { TimekeepingHistoryEntryRevision.where(company_id: company.id).pluck(:source_entry_id) }).to contain_exactly(1, 2, 3)
    end

    it "re-imports an overlapping later export without duplicating unchanged entries" do
      import_history!(company, admin, manifest, chunks)
      later_chunks = [ history_chunk("tax-hist-later", 0, entries: [ history_entry(1), history_entry(2), history_entry(6) ]) ]
      later = import_history!(company, admin, *history_export(later_chunks, export_id: "tax-hist-later"))

      expect(later.counts).to include("entries" => 3, "unchanged_revisions" => 2, "new_entries" => 1)
      expect(in_company { TimekeepingHistoryEntryRevision.where(company_id: company.id).count }).to eq(6)
    end
  end

  describe "a later correction to prior time" do
    let(:protecting_export) do
      { "public_id" => "exp-locked", "export_type" => "payroll_summary_csv", "checksum" => "b" * 64, "state" => "active",
        "protects_entries" => true, "start_date" => "2026-03-01", "end_date" => "2026-03-15",
        "generated_at" => "2026-03-16T09:00:00+10:00", "entry_ids" => [ 1 ] }
    end

    before do
      chunks = [ history_chunk("tax-hist-base", 0, entries: [ history_entry(1), history_entry(2), history_entry(3, "locked_at" => "2026-03-20T00:00:00Z") ],
                                                   exports: [ protecting_export ]) ]
      import_history!(company, admin, *history_export(chunks, export_id: "tax-hist-base"))
    end

    it "holds an unauthorized change to exported time, keeps both revisions and lets an authorized person accept it" do
      corrected = history_entry(1, "work_version" => 1, "hours" => 3.0)
      import_history!(company, admin, *history_export([ history_chunk("tax-hist-fix", 0, entries: [ corrected ]) ], export_id: "tax-hist-fix"))

      revisions = in_company { TimekeepingHistoryEntryRevision.where(company_id: company.id, source_entry_id: 1).order(:source_revision).to_a }
      expect(revisions.map { |revision| [ revision.source_revision, revision.acceptance, revision.recorded_minutes ] })
        .to eq([ [ 0, "accepted", 150 ], [ 1, "held", 180 ] ])
      expect(current_revision(1).source_revision).to eq(0)
      held = items("unauthorized_correction").sole
      expect(held.detail).to include("revision" => 1, "prior_revision" => 0, "prior_minutes" => 150, "minutes" => 180, "reason" => "exported")
      expect(held.allowed_dispositions).to eq(%w[accept_correction keep_prior_revision])

      in_company do
        Timekeeping::StaffTimeHistory::Disposition.new(company: company, actor: admin)
                                                  .record!(item_id: held.id, disposition: "accept_correction", reason: "Approved by Dafne on 3/21")
      end

      expect(current_revision(1)).to have_attributes(source_revision: 1, recorded_minutes: 180)
      expect(items("unauthorized_correction").sole).to have_attributes(status: "resolved", disposition: "accept_correction",
                                                                       disposition_reason: "Approved by Dafne on 3/21", disposed_by_user_id: admin.id)
      expect(in_company { TimekeepingHistoryEntryRevision.where(company_id: company.id, source_entry_id: 1).count }).to eq(2)
    end

    it "accepts an authorized correction to locked time and keeps the earlier revision as evidence" do
      corrected = history_entry(3, "work_version" => 1, "hours" => 2.0, "locked_at" => "2026-03-20T00:00:00Z",
                                   "correction" => { "reason" => "Wrong end time", "authorized_by" => "Dafne", "authorized_at" => "2026-04-01T00:00:00Z" })
      later = import_history!(company, admin, *history_export([ history_chunk("tax-hist-auth", 0, entries: [ corrected ]) ], export_id: "tax-hist-auth"))

      expect(later.counts).to include("authorized_corrections" => 1)
      expect(current_revision(3)).to have_attributes(source_revision: 1, recorded_minutes: 120, correction: include("reason" => "Wrong end time"))
      expect(in_company { TimekeepingHistoryEntryRevision.where(company_id: company.id, source_entry_id: 3).order(:source_revision).pluck(:recorded_minutes) })
        .to eq([ 150, 120 ])
      expect(items("unauthorized_correction")).to be_empty
    end

    it "takes an ordinary edit to unprotected time as the new current revision" do
      import_history!(company, admin, *history_export([ history_chunk("tax-hist-edit", 0, entries: [ history_entry(2, "work_version" => 2, "hours" => 1.0) ]) ],
                                                     export_id: "tax-hist-edit"))

      expect(current_revision(2)).to have_attributes(source_revision: 2, recorded_minutes: 60)
      expect(in_company { TimekeepingHistoryEntryRevision.where(company_id: company.id, source_entry_id: 2).count }).to eq(2)
    end

    it "flags a same-numbered revision with different contents instead of overwriting it" do
      import_history!(company, admin, *history_export([ history_chunk("tax-hist-dupe", 0, entries: [ history_entry(2, "hours" => 8.0) ]) ],
                                                     export_id: "tax-hist-dupe"))

      expect(current_revision(2).recorded_minutes).to eq(150)
      expect(items("revision_conflict").sole.detail).to include("revision" => 0)
    end

    it "keeps the original saved export when Tax later marks it stale" do
      stale = protecting_export.merge("state" => "stale", "stale_at" => "2026-04-02T00:00:00Z", "stale_reason" => "Corrected time")
      import_history!(company, admin, *history_export([ history_chunk("tax-hist-stale", 0, exports: [ stale ]) ], export_id: "tax-hist-stale"))

      snapshots = in_company { TimekeepingHistoryExport.where(company_id: company.id, public_id: "exp-locked").order(:id).pluck(:state, :tax_checksum) }
      expect(snapshots).to eq([ [ "active", "b" * 64 ], [ "stale", "b" * 64 ] ])
      expect(items("export_checksum_changed")).to be_empty
    end
  end

  describe "dispositions" do
    before do
      chunks = [ history_chunk("tax-hist-d", 0, entries: [ history_entry(1, "client_id" => 77, "user_id" => 501) ]) ]
      import_history!(company, admin, *history_export(chunks, export_id: "tax-hist-d"))
    end

    let(:disposition) { Timekeeping::StaffTimeHistory::Disposition.new(company: company, actor: admin) }

    it "keeps a decided item visible with its decision, and refuses a second decision or one without a reason" do
      item = items("unmapped_client").sole
      expect { in_company { disposition.record!(item_id: item.id, disposition: "exclude", reason: " ") } }
        .to raise_error(Timekeeping::StaffTimeHistory::ValidationError, /Say why/)
      expect { in_company { disposition.record!(item_id: item.id, disposition: "accept_correction", reason: "x") } }
        .to raise_error(Timekeeping::StaffTimeHistory::ValidationError, /offered decisions/)

      in_company { disposition.record!(item_id: item.id, disposition: "accept_as_is", reason: "Client closed before the move") }

      expect(item.reload).to have_attributes(status: "resolved", disposition: "accept_as_is")
      expect { in_company { disposition.record!(item_id: item.id, disposition: "exclude", reason: "again") } }
        .to raise_error(Timekeeping::StaffTimeHistory::ConflictError, /already settled/)
    end

    it "clears an unmapped staff item once the staff link exists and a later import completes" do
      expect(items("unmapped_staff").sole.status).to eq("open")
      link_tax_staff!(company, 501, employee: employee, actor: admin)

      import_history!(company, admin, *history_export([ history_chunk("tax-hist-d2", 0, entries: [ history_entry(1, "client_id" => 77) ]) ],
                                                     export_id: "tax-hist-d2"))

      expect(items("unmapped_staff").sole.status).to eq("cleared")
      expect(items("unmapped_client").sole.status).to eq("open")
    end
  end

  describe "access" do
    it "is refused for a company that isn't the practice company" do
      other = demo_company_for(organization, "sth-other")
      enable_phone_clock!(other)
      manifest, = history_export([ history_chunk("tax-hist-x", 0) ], export_id: "tax-hist-x")

      expect { TenantScope.with_company(other.id) { history_importer(other, admin).start!(manifest: manifest) } }
        .to raise_error(Timekeeping::PracticeChoices::NotPracticeCompany)
    end

    it "takes the Organization lock through OrganizationLock" do
      allow(OrganizationLock).to receive(:acquire!).and_call_original
      import_history!(company, admin, *history_export([ history_chunk("tax-hist-lock", 0, entries: [ history_entry(1) ]) ], export_id: "tax-hist-lock"))

      expect(OrganizationLock).to have_received(:acquire!).with(company.organization_id, mode: "FOR SHARE").at_least(:twice)
    end
  end
end
