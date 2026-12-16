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

  describe "checksums" do
    # Fixed by an independent implementation (Python: json.dumps(sort_keys=True,
    # separators=(",", ":"), ensure_ascii=False), then SHA-256 of the UTF-8
    # bytes), so a change to how Payroll canonicalizes an export fails here
    # before it makes every Tax export unreadable.
    let(:golden_value) do
      { "entries" => [ { "id" => 1, "hours" => 2.5, "paid" => false, "note" => nil, "tags" => [ [ 1, 2 ], [] ] },
                       { "id" => 2, "hours" => 1.0, "text" => "Réunion – 会計 😀 a/b", "rate" => 0.1 } ],
        "flag" => false, "none" => nil }
    end

    it "matches the golden vector for false, null, nested arrays, non-ASCII text and floats" do
      expect(JSON.generate(described_class.canonical(golden_value)))
        .to eq('{"entries":[{"hours":2.5,"id":1,"note":null,"paid":false,"tags":[[1,2],[]]},' \
               '{"hours":1.0,"id":2,"rate":0.1,"text":"Réunion – 会計 😀 a/b"}],"flag":false,"none":null}')
      expect(described_class.checksum(golden_value)).to eq("2d4da93c8a1e53a7ee67443910b9c94219534a19715f5054fe1fc1d1cd6a1738")
    end

    it "keeps false and null apart, and reads symbol keys like string keys" do
      expect(described_class.canonical("a" => false)).to eq("a" => false)
      expect(described_class.checksum("a" => false)).not_to eq(described_class.checksum("a" => nil))
      expect(described_class.checksum(golden_value.deep_symbolize_keys)).to eq(described_class.checksum(golden_value))
    end

    it "reads ids and chunk numbers only as plain positive numbers" do
      expect([ 1, "1", "9223372036854775807" ].map { |value| described_class.positive_id(value) }).to eq([ 1, 1, 9_223_372_036_854_775_807 ])
      expect([ "1abc", "0x10", "0", "-1", " 1", "", 0, 2**63, "9223372036854775808", nil, 1.5, [ 1 ] ].map { |value| described_class.positive_id(value) })
        .to all(be_nil)
      expect([ 0, "3" ].map { |value| described_class.chunk_index(value) }).to eq([ 0, 3 ])
      expect([ "1abc", "0x10", "010x", -1, "", nil, 2**40 ].map { |value| described_class.chunk_index(value) }).to all(be_nil)
    end
  end

  describe "the history locks" do
    it "read committed state under the locks, hold the company's advisory lock, and refuse a view-only support session" do
      inside = nil
      ActiveRecord::Base.cache do
        in_company do
          described_class.with_history_locks(company) do |locked_company, _latest|
            inside = {
              cache: ActiveRecord::Base.connection.query_cache_enabled,
              advisory: ActiveRecord::Base.connection.select_value("SELECT COUNT(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid() AND granted"),
              company_id: locked_company.id
            }
          end
        end
      end
      expect(inside).to include(cache: false, company_id: company.id)
      expect(inside[:advisory]).to be >= 1

      manifest, chunks = history_export([ history_chunk("tax-hist-ro", 0, entries: [ history_entry(1) ]) ], export_id: "tax-hist-ro")
      importer = history_importer(company, admin)
      import = in_company { importer.start!(manifest: manifest) }
      allow(Current).to receive(:view_as_grant).and_return(Object.new)
      calls = {
        start: -> { importer.start!(manifest: manifest) },
        chunk: -> { importer.apply_chunk!(import_id: import.id, index: 0, chunk: chunks[0]) },
        stop: -> { importer.stop!(import_id: import.id, reason: "Wrong file") },
        dispose: -> { Timekeeping::StaffTimeHistory::Disposition.new(company: company, actor: admin).record!(item_id: 1, disposition: "exclude", reason: "x") }
      }
      calls.each_value { |call| expect { in_company(&call) }.to raise_error(ActiveRecord::ReadOnlyError) }
      expect(import.reload).to have_attributes(status: "in_progress", next_chunk: 0)
    end

    it "records each write's audit row in the same transaction, with the reason on a stop and a decision" do
      chunks = [ history_chunk("tax-hist-audit", 0, entries: [ history_entry(1, "client_id" => 77) ]),
                 history_chunk("tax-hist-audit", 1, entries: [ history_entry(2) ]) ]
      manifest, = history_export(chunks, export_id: "tax-hist-audit")
      importer = history_importer(company, admin)
      import = in_company { importer.start!(manifest: manifest) }
      in_company { importer.apply_chunk!(import_id: import.id, index: 0, chunk: chunks[0]) }

      # A chunk that fails takes its audit row with it.
      allow(TimekeepingHistoryEntryRevision).to receive(:create!).and_raise(ActiveRecord::ConnectionFailed, "connection lost")
      expect { in_company { importer.apply_chunk!(import_id: import.id, index: 1, chunk: chunks[1]) } }.to raise_error(ActiveRecord::ConnectionFailed)
      allow(TimekeepingHistoryEntryRevision).to receive(:create!).and_call_original
      expect(AuditLog.where(action: "timekeeping_staff_time_history#apply_chunk").map { |row| row.metadata["chunk"] }).to eq([ 1 ])

      in_company { importer.stop!(import_id: import.id, reason: "Tax regenerated it") }
      fresh = import_history!(company, admin, *history_export([ history_chunk("tax-hist-audit-2", 0, entries: [ history_entry(1, "client_id" => 77) ]) ],
                                                              export_id: "tax-hist-audit-2"))
      item = items("unmapped_client").sole
      in_company { Timekeeping::StaffTimeHistory::Disposition.new(company: company, actor: admin).record!(item_id: item.id, disposition: "exclude", reason: "Closed client") }

      expect(AuditLog.where(action: "timekeeping_staff_time_history#create_import").order(:id).map { |row| row.metadata["export_id"] })
        .to eq([ "tax-hist-audit", "tax-hist-audit-2" ])
      stopped = AuditLog.where(action: "timekeeping_staff_time_history#stop_import").sole
      expect(stopped).to have_attributes(record_type: "TimekeepingHistoryImport", record_id: import.id)
      expect(stopped.metadata).to include("reason" => "Tax regenerated it", "chunk" => 1, "source" => "cornerstone_tax")
      expect(AuditLog.where(action: "timekeeping_staff_time_history#dispose_item").sole.metadata)
        .to include("kind" => "unmapped_client", "disposition" => "exclude", "reason" => "Closed client")
      expect(fresh.status).to eq("completed")
    end
  end

  describe "input that can't be imported" do
    # Starts an export holding this chunk, sends it and returns the refusal,
    # then stops the import so the next one can start.
    def refused_chunk(chunk)
      manifest, chunks = history_export([ chunk ], export_id: chunk["export_id"])
      importer = history_importer(company, admin)
      import = in_company { importer.start!(manifest: manifest) }
      refusal = nil
      expect { in_company { importer.apply_chunk!(import_id: import.id, index: 0, chunk: chunks[0]) } }
        .to raise_error(Timekeeping::StaffTimeHistory::ValidationError) { |error| refusal = error }
      in_company { importer.stop!(import_id: import.id, reason: "Rehearsal") }
      refusal
    end

    {
      "more recorded time than one entry can hold" => [ { "hours" => 101 }, /hours can't be more than 100 hours/ ],
      "a negative number of hours" => [ { "hours" => -1 }, /hours must be a number from 0/ ],
      "an id past a 64-bit integer" => [ { "client_id" => 2**70 }, /client_id isn't a valid Tax id/ ],
      "a zero Tax user id" => [ { "user_id" => 0 }, /user_id isn't a valid Tax id/ ],
      "a negative work version" => [ { "work_version" => -1 }, /work version must be a whole number/ ],
      "a negative break" => [ { "break_minutes" => -5 }, /break minutes/ ],
      "a split with too many hours" => [ { "allocations" => [ { "id" => 1, "hours" => 500, "client_id" => 2 } ] }, /split hours can't be more than 100 hours/ ],
      "a split with an invalid client" => [ { "allocations" => [ { "id" => 1, "hours" => 1, "client_id" => -3 } ] }, /split client_id isn't a valid Tax id/ ],
      "a status that isn't text" => [ { "approval_status" => 7 }, /approval_status must be text/ ]
    }.each do |label, (overrides, message)|
      it "refuses an entry with #{label}, naming the entry and saving nothing from the chunk" do
        error = refused_chunk(history_chunk("tax-hist-bad", 0, entries: [ history_entry(6), history_entry(7, overrides) ]))

        expect(error).to have_attributes(code: "invalid_chunk", status: :unprocessable_entity)
        expect(error.message).to match(/Time entry 7 in chunk 1 is incomplete/).and match(message)
        expect(in_company { TimekeepingHistoryEntryRevision.where(company_id: company.id).count }).to eq(0)
        expect(in_company { TimekeepingHistoryImport.sole }).to have_attributes(failed_attempts: 0, last_error_code: nil, next_chunk: 0)
      end
    end

    it "keeps a period only when it has both a type and a valid start date" do
      chunks = [ history_chunk("tax-hist-period", 0, entries: [
        history_entry(1, "period_type" => "quarter", "period_start" => "not a date"),
        history_entry(2, "period_type" => nil, "period_start" => "2026-01-01"),
        history_entry(3, "period_type" => "quarter", "period_start" => "2026-01-01")
      ]) ]
      import_history!(company, admin, *history_export(chunks, export_id: "tax-hist-period"))

      expect([ 1, 2, 3 ].map { |id| current_revision(id).slice(:period_type, :period_start).values }).to eq(
        [ [ nil, nil ], [ nil, nil ], [ "quarter", Date.new(2026, 1, 1) ] ]
      )
    end

    it "refuses an export or practice reference with an out-of-range id, a long public id or backwards dates" do
      export = { "public_id" => "exp-ok", "export_type" => "payroll_hours_pdf", "checksum" => "a" * 64, "state" => "active",
                 "start_date" => "2026-03-01", "end_date" => "2026-03-15", "generated_at" => "2026-03-16T09:00:00+10:00", "entry_ids" => [ 1 ] }
      {
        "a 194-character public id" => { "exports" => [ export.merge("public_id" => "x" * 194) ] },
        "dates that run backwards" => { "exports" => [ export.merge("start_date" => "2026-03-15", "end_date" => "2026-03-01") ] },
        "an entry id that isn't a number" => { "exports" => [ export.merge("entry_ids" => [ 1, "2" ]) ] },
        "a reference id past a 64-bit integer" => { "practice_references" => [ { "kind" => "tax_return", "id" => 2**70, "entry_id" => 1 } ] },
        "a reference to entry zero" => { "practice_references" => [ { "kind" => "tax_return", "id" => 5, "entry_id" => 0 } ] },
        "a reference whose client id isn't a number" => { "practice_references" => [ { "kind" => "operation_task", "id" => 5, "entry_id" => 1, "client_id" => "2" } ] }
      }.each_with_index do |(label, parts), index|
        error = refused_chunk(history_chunk("tax-hist-bad-#{index}", 0, entries: [ history_entry(1) ]).merge(parts))
        expect(error.code).to eq("invalid_chunk"), label
      end
      expect(in_company { [ TimekeepingHistoryExport.count, TimekeepingHistoryPracticeReference.count, TimekeepingHistoryEntryRevision.count ] }).to eq([ 0, 0, 0 ])
    end

    it "refuses a manifest whose review-state counts or users can't be used" do
      manifest, = history_export([ history_chunk("tax-hist-m", 0, entries: [ history_entry(1) ]) ], export_id: "tax-hist-m")
      importer = history_importer(company, admin)
      bad = [
        manifest.deep_merge("expected" => { "by_approval_status" => { "approved" => "1" } }),
        manifest.deep_merge("expected" => { "by_approval_status" => [ 1 ] }),
        manifest.deep_merge("expected" => { "by_approval_status" => { "approved" => -1 } }),
        manifest.merge("users" => [ { "id" => 0, "role" => "employee" } ]),
        manifest.merge("users" => [ { "id" => 5, "role" => 3 } ]),
        manifest.merge("range" => { "start" => "2026-06-01", "end" => "2026-05-01" }),
        manifest.merge("range" => { "start" => "2026-W01-1", "end" => "2025-W01-1" })
      ]
      bad.each do |candidate|
        expect { in_company { importer.start!(manifest: candidate) } }.to raise_error(Timekeeping::StaffTimeHistory::ValidationError) { |error| expect(error.code).to eq("invalid_manifest") }
      end
    end

    it "answers an unknown or malformed import, item or chunk number without a database error" do
      manifest, chunks = history_export([ history_chunk("tax-hist-ids", 0, entries: [ history_entry(1) ]) ], export_id: "tax-hist-ids")
      importer = history_importer(company, admin)
      import = in_company { importer.start!(manifest: manifest) }
      disposition = Timekeeping::StaffTimeHistory::Disposition.new(company: company, actor: admin)

      [ "1abc", "0", 2**70, "99999999999999999999", import.id + 1000, nil ].each do |id|
        expect { in_company { importer.apply_chunk!(import_id: id, index: 0, chunk: chunks[0]) } }
          .to raise_error(Timekeeping::StaffTimeHistory::NotFoundError) { |error| expect(error).to have_attributes(code: "import_not_found", status: :not_found) }
        expect { in_company { importer.stop!(import_id: id, reason: "Wrong file") } }.to raise_error(Timekeeping::StaffTimeHistory::NotFoundError)
        expect { in_company { disposition.record!(item_id: id, disposition: "exclude", reason: "x") } }
          .to raise_error(Timekeeping::StaffTimeHistory::NotFoundError) { |error| expect(error.code).to eq("item_not_found") }
      end
      [ "1abc", "0x1", "-1", "", nil, 2**40 ].each do |index|
        expect { in_company { importer.apply_chunk!(import_id: import.id, index: index, chunk: chunks[0]) } }
          .to raise_error(Timekeeping::StaffTimeHistory::ValidationError, /Chunk number is missing/)
      end
    end

    it "treats a reason that isn't a string as missing" do
      manifest, = history_export([ history_chunk("tax-hist-reason", 0, entries: [ history_entry(1) ]) ], export_id: "tax-hist-reason")
      importer = history_importer(company, admin)
      import = in_company { importer.start!(manifest: manifest) }

      [ { "a" => 1 }, [ "why" ], 42, nil, " " ].each do |reason|
        expect { in_company { importer.stop!(import_id: import.id, reason: reason) } }
          .to raise_error(Timekeeping::StaffTimeHistory::ValidationError) { |error| expect(error.code).to eq("reason_required") }
      end
      expect(import.reload.status).to eq("in_progress")
    end
  end

  describe "a failed chunk" do
    let(:chunks) { [ history_chunk("tax-hist-fail", 0, entries: [ history_entry(1) ]) ] }
    let(:manifest) { history_export(chunks, export_id: "tax-hist-fail").first }
    let(:started) { in_company { history_importer(company, admin).start!(manifest: manifest) } }

    it "doesn't count a refused or timed-out attempt against the import, only a failure while writing it" do
      refused = Timekeeping::StaffTimeHistory::Importer.new(company: company, actor: admin, authorize: ->(_company) { raise ArgumentError, "access changed" })
      expect { in_company { refused.apply_chunk!(import_id: started.id, index: 0, chunk: chunks[0]) } }.to raise_error(ArgumentError, "access changed")

      importer = history_importer(company, admin)
      [ ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked ].each do |error_class|
        allow(TimekeepingHistoryEntryRevision).to receive(:create!).and_raise(error_class)
        expect { in_company { importer.apply_chunk!(import_id: started.id, index: 0, chunk: chunks[0]) } }.to raise_error(error_class)
      end
      expect(started.reload).to have_attributes(failed_attempts: 0, last_error_code: nil, last_failed_at: nil)

      allow(TimekeepingHistoryEntryRevision).to receive(:create!).and_raise(ActiveRecord::ConnectionFailed, "connection lost")
      expect { in_company { importer.apply_chunk!(import_id: started.id, index: 0, chunk: chunks[0]) } }.to raise_error(ActiveRecord::ConnectionFailed)
      expect(started.reload).to have_attributes(failed_attempts: 1, last_error_code: "unexpected")
    end
  end

  describe "serialized starts" do
    it "answers a unique-index collision with the existing import or the unfinished one, not a database error" do
      manifest, = history_export([ history_chunk("tax-hist-first", 0, entries: [ history_entry(1) ]) ], export_id: "tax-hist-first")
      other, = history_export([ history_chunk("tax-hist-second", 0, entries: [ history_entry(2) ]) ], export_id: "tax-hist-second")
      importer = history_importer(company, admin)
      first = in_company { importer.start!(manifest: manifest) }

      # Another path inserted an import after this one read the latest.
      allow(TimekeepingHistoryImport).to receive(:create!).and_raise(ActiveRecord::RecordNotUnique)
      expect { in_company { importer.start!(manifest: other) } }
        .to raise_error(Timekeeping::StaffTimeHistory::ConflictError) { |error| expect(error).to have_attributes(code: "import_in_progress", details: { import_id: first.id, export_id: "tax-hist-first" }) }
      expect(in_company { importer.start!(manifest: manifest) }.id).to eq(first.id)
    end
  end

  describe "corrections to a revision that was accepted after being held" do
    let(:locked_entry) { history_entry(3, "locked_at" => "2026-03-20T00:00:00Z") }

    before do
      import_history!(company, admin, *history_export([ history_chunk("tax-hist-chain-0", 0, entries: [ locked_entry ]) ], export_id: "tax-hist-chain-0"))
    end

    def correct(entry_id, version, hours, export_id, **extra)
      import_history!(company, admin, *history_export(
        [ history_chunk(export_id, 0, entries: [ history_entry(entry_id, "work_version" => version, "hours" => hours, "locked_at" => "2026-03-20T00:00:00Z", **extra) ]) ],
        export_id: export_id
      ))
    end

    it "holds a later unauthorized change against the accepted revision, not the original" do
      correct(3, 1, 2.0, "tax-hist-chain-1")
      held = items("unauthorized_correction").sole
      expect(held.detail).to include("revision" => 1, "prior_revision" => 0, "prior_minutes" => 150)
      in_company { Timekeeping::StaffTimeHistory::Disposition.new(company: company, actor: admin).record!(item_id: held.id, disposition: "accept_correction", reason: "Dafne OK") }
      expect(current_revision(3)).to have_attributes(source_revision: 1, recorded_minutes: 120)

      later = correct(3, 2, 1.0, "tax-hist-chain-2")

      revisions = in_company { TimekeepingHistoryEntryRevision.where(company_id: company.id, source_entry_id: 3).order(:source_revision).pluck(:source_revision, :acceptance) }
      expect(revisions).to eq([ [ 0, "accepted" ], [ 1, "held" ], [ 2, "held" ] ])
      expect(later.counts).to include("held_corrections" => 1)
      expect(current_revision(3).source_revision).to eq(1)
      second = items("unauthorized_correction").find { |item| item.detail["revision"] == 2 }
      expect(second.detail).to include("prior_revision" => 1, "prior_minutes" => 120, "minutes" => 60, "reason" => "locked")
      expect(second.detail["prior_revision_id"]).to eq(in_company { TimekeepingHistoryEntryRevision.find_by!(source_entry_id: 3, source_revision: 1).id })

      presenter = Timekeeping::StaffTimeHistory::Presenter.new(company: company)
      entry = in_company { presenter.entry(3) }
      expect(entry["revisions"].map { |revision| [ revision["revision"], revision["current"] ] }).to eq([ [ 0, false ], [ 1, true ], [ 2, false ] ])
      expect(in_company { described_class.current_revisions(company, source_entry_id: 3).pluck(:source_revision) }).to eq([ 1 ])
    end

    it "takes an authorized change over the accepted revision as the new current one" do
      correct(3, 1, 2.0, "tax-hist-chain-3")
      held = items("unauthorized_correction").sole
      in_company { Timekeeping::StaffTimeHistory::Disposition.new(company: company, actor: admin).record!(item_id: held.id, disposition: "accept_correction", reason: "Dafne OK") }

      later = correct(3, 2, 1.0, "tax-hist-chain-4", "correction" => { "reason" => "Wrong end time", "authorized_by" => "Dafne", "authorized_at" => "2026-04-01T00:00:00Z" })

      expect(later.counts).to include("authorized_corrections" => 1)
      expect(current_revision(3)).to have_attributes(source_revision: 2, recorded_minutes: 60)
    end
  end

  describe "a decision that is already made" do
    let(:disposition) { Timekeeping::StaffTimeHistory::Disposition.new(company: company, actor: admin) }

    before do
      import_history!(company, admin, *history_export([ history_chunk("tax-hist-r1", 0, entries: [ history_entry(1, "client_id" => 77) ]) ], export_id: "tax-hist-r1"))
    end

    it "keeps the resolved item's decision and detail when a later import finds more of the same problem, in the service and the database" do
      item = items("unmapped_client").sole
      expect(item.detail).to include("entries" => 1)
      in_company { disposition.record!(item_id: item.id, disposition: "accept_as_is", reason: "Client closed before the move") }

      later = import_history!(company, admin, *history_export([ history_chunk("tax-hist-r2", 0, entries: [ history_entry(1, "client_id" => 77), history_entry(2, "client_id" => 77) ]) ],
                                                               export_id: "tax-hist-r2"))

      kept = items("unmapped_client").sole
      expect(kept).to have_attributes(status: "resolved", disposition: "accept_as_is", disposition_reason: "Client closed before the move",
                                      disposed_by_user_id: admin.id, last_import_id: later.id)
      expect(kept.detail).to include("entries" => 1)

      statements = [
        "UPDATE timekeeping_history_reconciliation_items SET detail = '{}' WHERE id = #{kept.id}",
        "UPDATE timekeeping_history_reconciliation_items SET status = 'open', disposition = NULL, disposition_reason = NULL, disposed_by_user_id = NULL, disposed_at = NULL WHERE id = #{kept.id}",
        "UPDATE timekeeping_history_reconciliation_items SET disposition_reason = 'something else' WHERE id = #{kept.id}",
        "UPDATE timekeeping_history_reconciliation_items SET disposition = 'exclude' WHERE id = #{kept.id}"
      ]
      statements.each do |sql|
        expect { ActiveRecord::Base.transaction(requires_new: true) { ActiveRecord::Base.connection.execute(sql) } }
          .to raise_error(ActiveRecord::StatementInvalid, /keeps its decision and the detail/)
      end
    end

    it "freezes a finished import and its identity in the database" do
      import = in_company { TimekeepingHistoryImport.sole }
      other = create(:user, role: :org_admin, organization: organization, company: company)
      {
        "SET failed_attempts = 3 WHERE id = #{import.id}" => /frozen/,
        "SET last_error_code = 'x' WHERE id = #{import.id}" => /frozen/,
        "SET range_start = '2026-02-01' WHERE id = #{import.id}" => /identity is immutable/,
        "SET range_end = '2026-12-01' WHERE id = #{import.id}" => /identity is immutable/,
        "SET started_by_user_id = #{other.id} WHERE id = #{import.id}" => /identity is immutable/
      }.each do |change, message|
        expect { ActiveRecord::Base.transaction(requires_new: true) { ActiveRecord::Base.connection.execute("UPDATE timekeeping_history_imports #{change}") } }
          .to raise_error(ActiveRecord::StatementInvalid, message)
      end
    end
  end

  describe "a decision made while an import is unfinished" do
    it "still re-checks the accepted revision, without reporting entries the unfinished import hasn't brought yet" do
      protecting = { "public_id" => "exp-locked", "export_type" => "payroll_summary_csv", "checksum" => "b" * 64, "state" => "active",
                     "protects_entries" => true, "start_date" => "2026-03-01", "end_date" => "2026-03-15",
                     "generated_at" => "2026-03-16T09:00:00+10:00", "entry_ids" => [ 1 ] }
      import_history!(company, admin, *history_export([ history_chunk("tax-hist-p0", 0, entries: [ history_entry(1) ], exports: [ protecting ]) ], export_id: "tax-hist-p0"))
      import_history!(company, admin, *history_export([ history_chunk("tax-hist-p1", 0, entries: [ history_entry(1, "work_version" => 1, "hours" => 3.0, "client_id" => 88) ]) ],
                                                      export_id: "tax-hist-p1"))
      held = items("unauthorized_correction").sole

      chunks = [ history_chunk("tax-hist-p2", 0, practice_references: [ { "kind" => "tax_return", "id" => 900, "entry_id" => 50 } ]),
                 history_chunk("tax-hist-p2", 1, entries: [ history_entry(50) ]) ]
      manifest, = history_export(chunks, export_id: "tax-hist-p2")
      importer = history_importer(company, admin)
      import = in_company { importer.start!(manifest: manifest) }
      in_company { importer.apply_chunk!(import_id: import.id, index: 0, chunk: chunks[0]) }

      in_company { Timekeeping::StaffTimeHistory::Disposition.new(company: company, actor: admin).record!(item_id: held.id, disposition: "accept_correction", reason: "Dafne OK") }

      # The accepted revision's unmapped client is found; the reference's entry hasn't arrived and isn't reported.
      expect(items("unmapped_client").map { |item| item.subject_key }).to include("client:88")
      expect(items("orphan_reference")).to be_empty

      in_company { importer.apply_chunk!(import_id: import.id, index: 1, chunk: chunks[1]) }
      expect(import.reload.status).to eq("completed")
      expect(items("orphan_reference")).to be_empty
    end
  end

  describe "a role change that leaves entries unchanged" do
    it "follows the newest manifest's role for each Tax user, and clears once they are an employee again" do
      chunks = [ history_chunk("tax-hist-role-1", 0, entries: [ history_entry(1), history_entry(2, "user_id" => 502) ]) ]
      import_history!(company, admin, *history_export(chunks, export_id: "tax-hist-role-1"))
      workspace = -> { in_company { Timekeeping::StaffTimeHistory::Reconciliation.new(company: company).summary["by_worker"] } }
      expect(items("staff_role_changed").map(&:subject_key)).to eq([ "tax_user:502" ])
      expect(workspace.call.to_h { |row| [ row["tax_user_id"], row["role"] ] }).to eq(501 => "employee", 502 => "client")

      users = [ { "id" => 501, "role" => "client", "email" => "ana@demo-practice.example" }, { "id" => 502, "role" => "employee", "email" => "former-staff@demo-practice.example" } ]
      import_history!(company, admin, *history_export([ history_chunk("tax-hist-role-2", 0, entries: [ history_entry(1), history_entry(2, "user_id" => 502) ]) ],
                                                      export_id: "tax-hist-role-2", users: users))

      expect(items("staff_role_changed").map { |item| [ item.subject_key, item.status ] }).to contain_exactly([ "tax_user:502", "cleared" ], [ "tax_user:501", "open" ])
      expect(workspace.call.to_h { |row| [ row["tax_user_id"], row["role"] ] }).to eq(501 => "client", 502 => "employee")
    end
  end
end
