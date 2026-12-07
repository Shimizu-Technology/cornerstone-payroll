# frozen_string_literal: true

require "rails_helper"

# p2.07: profitability across the move from Tax's hours to Payroll's own time.
RSpec.describe ClientProfitability::Report, "across the time change" do
  include PracticeChoicesHelpers

  let(:organization) { create(:organization) }
  let(:practice) { demo_company_for(organization, "p207-practice") }
  let(:acme) { create(:company, organization: organization, name: "Acme Bakery") }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: practice) }
  let(:mark) { create(:employee, company: practice, first_name: "Mark", last_name: "Santos") }
  let(:benjo) { create(:employee, company: practice, first_name: "Benjo", last_name: "Cruz") }
  let(:nina) { create(:employee, company: practice, first_name: "Nina", last_name: "Flores") } # no Tax identity
  let(:import) do
    WorkHourImport.create!(organization: organization, range_start: Date.new(2026, 11, 1), range_end: Date.new(2026, 12, 31),
                           status: "succeeded", finished_at: Time.current)
  end
  let(:settings) { ClientProfitabilitySetting.for(organization) }

  def tax_hours(tax_user_id, hours, work_date:, client_id: 2, approval_state: "approved", period_type: nil, period_start: nil, period_label: nil)
    WorkHourRow.create!(organization: organization, work_hour_import: import, tax_user_id: tax_user_id, email: "user#{tax_user_id}@example.com",
                        work_date: work_date, tax_client_id: client_id, client_name: client_id ? "Alpha Co" : "Unassigned", unassigned: client_id.nil?,
                        category: "Bookkeeping", hours: hours, approval_state: approval_state, period_type: period_type,
                        period_start: period_start, period_label: period_label)
  end

  # A Log my day submission as p2.03 stores it: the log, its first revision
  # and one line per entry.
  def day_log(employee, work_date:, lines:, approved: false)
    TenantScope.with_company(practice.id) do
      subject = TimekeepingClockSubject.find_or_create_by!(company: practice, employee: employee)
      total = lines.sum { |line| line[:minutes] }
      log = TimekeepingWorkLog.create!(company: practice, clock_subject: subject, employee: employee, kind: "day_log", work_date: work_date,
                                       created_by_user: admin, total_minutes: total, review_status: approved ? "approved" : "pending",
                                       reviewed_by_user: approved ? admin : nil, reviewed_at: approved ? Time.current : nil)
      revision = TimekeepingWorkLogRevision.create!(company: practice, work_log: log, revision_number: 1, author_user: admin, author_kind: "worker",
                                                    total_minutes: total, action_key: "log-#{SecureRandom.hex(6)}", request_fingerprint: SecureRandom.hex(32))
      lines.each.with_index(1) do |line, position|
        client = line[:client] && practice_choice(practice, "client", line[:client])
        TimekeepingWorkLine.create!(company: practice, work_log: log, revision: revision, position: position, minutes: line[:minutes],
                                    work_date: work_date, client_choice: client, client_name_snapshot: client&.name, client_source_id: client&.source_id,
                                    internal_client: client&.internal || false, catalog_revision: client && "rev-1",
                                    period_type: line[:period_type], period_start: line[:period_start])
      end
      log
    end
  end

  def switch_date!(effective_on, subject_kind: "company", tax_user_id: nil, user_id: nil)
    ClientProfitability::SwitchDates.new(organization: organization, actor: admin, settings: settings.reload)
                                    .set!(subject_kind: subject_kind, effective_on: effective_on, reason: "Moving to the Payroll clock",
                                          tax_user_id: tax_user_id, user_id: user_id)
  end

  def report(from: "2026-12", through: "2026-12", **options)
    TenantScope.as_system(reason: "Profitability spec") do
      described_class.new(organization: organization, settings: settings.reload, period: ClientProfitability::Period.parse(from, through),
                          **options).call
    end
  end

  def line(result, name)
    (result[:clients] + result[:unassigned] + [ result[:overhead] ].compact).find { |entry| entry[:name] == name }
  end

  before do
    FinanceBook.default_for!(organization)
    refresh_practice_choices!(practice)
    WorkHourClientLink.create!(organization: organization, tax_client_id: 2, disposition: "company", company: acme)
    WorkHourStaffLink.create!(organization: organization, tax_user_id: 12, disposition: "employee", employee: mark)
    WorkHourStaffLink.create!(organization: organization, tax_user_id: 13, disposition: "employee", employee: benjo)
  end

  context "before the practice company uses Payroll's own time" do
    it "is exactly the report it was: no new keys, the same lines and totals" do
      allow(ModuleSwitch).to receive(:on?).and_call_original
      allow(ModuleSwitch).to receive(:on?).with(practice, Timekeeping::PhoneClock::SWITCH_KEY).and_return(false)
      tax_hours(12, 3, work_date: Date.new(2026, 12, 2))
      tax_hours(13, 1, work_date: Date.new(2026, 12, 2), client_id: nil)

      result = report
      expect(result).not_to have_key(:time_sources)
      expect(result[:coverage]).not_to have_key(:months)
      expect(result[:totals]).not_to have_key(:unresolved_hours)
      expect(result[:clients].first).not_to have_key(:service_periods)
      expect(result[:clients].first[:people].first).not_to have_key(:person_key)
      expect(result[:unassigned].map { |entry| entry.slice(:kind, :name, :hours) }).to eq([ { kind: "no_client", name: "No client chosen in Tax", hours: "1.00" } ])
      expect(result[:totals]).to include(hours: "4.00", pending_hours: "0.00")
    end
  end

  context "with switch dates" do
    before do
      tax_hours(12, 3, work_date: Date.new(2026, 12, 2), period_type: "month", period_start: Date.new(2026, 11, 1), period_label: "November 2026")
      tax_hours(12, 5, work_date: Date.new(2026, 12, 9)) # after Mark's switch: Payroll time counts instead
      tax_hours(13, 4, work_date: Date.new(2026, 12, 9)) # Benjo hasn't moved: same day, still counts
      tax_hours(13, 1, work_date: Date.new(2026, 12, 10), approval_state: "pending")

      day_log(mark, work_date: Date.new(2026, 12, 3), lines: [ { minutes: 120, client: 2 } ]) # before his switch: not counted
      day_log(mark, work_date: Date.new(2026, 12, 9), approved: true,
                    lines: [ { minutes: 90, client: 2, period_type: "quarter", period_start: Date.new(2026, 10, 1) }, { minutes: 30, client: 1 } ])
      day_log(mark, work_date: Date.new(2026, 12, 10), lines: [ { minutes: 60, client: nil } ]) # pending, no client
      switch_date!(Date.new(2026, 12, 8), subject_kind: "tax_user", tax_user_id: 12)
    end

    it "counts each person and day from one source and lists the rest as unresolved" do
      result = report

      expect(line(result, "Acme Bakery")).to include(hours: "8.50", pending_hours: "1.00") # Tax 3 + Tax 4 (Benjo) + Payroll 1.5
      expect(result[:overhead]).to include(hours: "0.50")
      expect(line(result, "No client chosen")).to include(hours: "0.00", pending_hours: "1.00")
      expect(result[:totals]).to include(hours: "9.00", pending_hours: "2.00", unresolved_hours: "7.00")

      sources = result.dig(:time_sources, :sources).to_h { |source| [ source[:source], source.slice(:hours, :pending_hours) ] }
      expect(sources).to eq("legacy" => { hours: "7.00", pending_hours: "1.00" }, "native" => { hours: "2.00", pending_hours: "1.00" },
                            "time_only" => { hours: "0.00", pending_hours: "0.00" })

      unresolved = result.dig(:time_sources, :unresolved, :items).map { |item| item.slice(:reason, :name, :source, :hours, :from, :through) }
      expect(unresolved).to eq([
        { reason: "tax_after_switch", name: "Mark Santos", source: "legacy", hours: "5.00", from: "2026-12-09", through: "2026-12-09" },
        { reason: "payroll_before_switch", name: "Mark Santos", source: "native", hours: "2.00", from: "2026-12-03", through: "2026-12-03" }
      ])
    end

    it "pools a person's Tax and Payroll hours and costs them once" do
      mark_on_acme = line(report, "Acme Bakery")[:people].find { |person| person[:name] == "Mark Santos" }
      expect(mark_on_acme).to include(tax_user_id: 12, person_key: "12", hours: "4.50")
      expect(mark_on_acme[:sources]).to eq([ { source: "legacy", hours: "3.00", pending_hours: "0.00" },
                                             { source: "native", hours: "1.50", pending_hours: "0.00" } ])
    end

    it "keeps each line's service periods from Tax and Payroll" do
      expect(line(report, "Acme Bakery")[:service_periods]).to eq([
        { period_type: "quarter", period_start: "2026-10-01", label: "Q4 2026", hours: "1.50", pending_hours: "0.00" },
        { period_type: "month", period_start: "2026-11-01", label: "November 2026", hours: "3.00", pending_hours: "0.00" },
        { period_type: nil, period_start: nil, label: "No service period", hours: "4.00", pending_hours: "1.00" }
      ])
    end

    it "classifies months as confirmed Tax, changing over or Payroll time" do
      switch_date!(Date.new(2027, 1, 1))
      WorkHourImport.create!(organization: organization, range_start: Date.new(2026, 11, 1), range_end: Date.new(2026, 12, 31),
                             status: "succeeded", finished_at: Time.current)
      result = report(from: "2026-11", through: "2027-01")

      expect(result.dig(:coverage, :months).map { |month| month.slice(:month, :classification) }).to eq([
        { month: "2026-11", classification: "confirmed_legacy" },
        { month: "2026-12", classification: "transition" },
        { month: "2027-01", classification: "native" }
      ])
      expect(result.dig(:coverage, :missing_months)).to eq([])
    end

    it "costs Payroll-only staff from their own pay, and time-only contributors at no cost" do
      period = create(:pay_period, :committed, company: practice, start_date: Date.new(2026, 11, 20), end_date: Date.new(2026, 12, 4),
                                               pay_date: Date.new(2026, 12, 10))
      create(:payroll_item, company: practice, employee: nina, pay_period: period, gross_pay: 1000, employer_social_security_tax: 62,
                            employer_medicare_tax: 14.5)
      contributor = create(:user, role: :org_admin, organization: organization, company: practice, name: "Dafne Shimizu")
      TenantScope.with_company(practice.id) do
        grant = TimekeepingTimeOnlyGrant.create!(company: practice, user: contributor, grant_reason: "Owner", granted_by_user: admin,
                                                 granted_at: Time.current)
        TimekeepingTimeOnlyEntry.create!(company: practice, grant: grant, user: contributor, work_date: Date.new(2026, 12, 11), minutes: 150,
                                         description: "Client review", action_key: "to-1", request_fingerprint: SecureRandom.hex(32),
                                         submitted_at: Time.current)
      end
      day_log(nina, work_date: Date.new(2026, 12, 11), approved: true, lines: [ { minutes: 240, client: 2 } ])
      switch_date!(Date.new(2026, 12, 1))

      result = report
      nina_row = result[:staff].find { |person| person[:name] == "Nina Flores" }
      expect(nina_row).to include(status: "employee", hours: "4.00", cost: "1076.50", tax_user_ids: [])
      expect(line(result, "Acme Bakery")[:people].find { |person| person[:name] == "Nina Flores" })
        .to include(tax_user_id: nil, person_key: "employee:#{nina.id}", linked: true, cost: "1076.50")
      expect(line(result, "Time-only contributions (no client)")).to include(kind: "time_only", hours: "2.50", cost: "0.00")
      expect(result[:staff].find { |person| person[:name] == "Dafne Shimizu" }).to include(status: "time_only", cost: nil, hours: "2.50")
      expect(result.dig(:time_sources, :sources).find { |source| source[:source] == "time_only" }).to include(hours: "2.50")
      expect(result[:unallocated_costs]).to eq([])
    end

    it "keeps a denied or needs-correction clock session out of every total" do
      allow(Timekeeping::WorkLines).to receive(:profitability_rows).and_wrap_original do |original, **args|
        original.call(**args) + [ {
          employee_id: mark.id, source: "shift_split", work_date: Date.new(2026, 12, 11), minutes: 300, client_source_id: 2,
          client_name: "Alpha Co", internal_client: false, category_source_id: nil, task_source_id: nil, category_name: nil, task_name: nil,
          period_type: nil, period_start: nil, work_log_id: 9_999, shift_id: 77, revision_number: 1, review_status: "denied"
        } ]
      end
      result = report

      expect(result[:totals]).to include(hours: "9.00", unresolved_hours: "12.00")
      expect(result.dig(:time_sources, :unresolved, :items).last).to include(reason: "review_not_approved", hours: "5.00")
    end

    it "uses the latest revision of a corrected work log and says so" do
      log = TimekeepingWorkLog.find_by!(employee_id: mark.id, work_date: Date.new(2026, 12, 9))
      TenantScope.with_company(practice.id) do
        revision = TimekeepingWorkLogRevision.create!(company: practice, work_log: log, revision_number: 2, author_user: admin, author_kind: "reviewer",
                                                      reason: "Split was wrong", total_minutes: 180, action_key: "fix-1", request_fingerprint: SecureRandom.hex(32))
        alpha = practice_choice(practice, "client", 2)
        TimekeepingWorkLine.create!(company: practice, work_log: log, revision: revision, position: 1, minutes: 180, work_date: log.work_date,
                                    client_choice: alpha, client_name_snapshot: alpha.name, client_source_id: 2, catalog_revision: "rev-1")
        log.update!(current_revision_number: 2, total_minutes: 180, version: log.version + 1)
      end

      result = report
      expect(line(result, "Acme Bakery")).to include(hours: "10.00")
      expect(result[:overhead]).to be_nil
      expect(result.dig(:time_sources, :corrections)).to include(payroll_count: 1)
      expect(result.dig(:time_sources, :corrections, :payroll).first).to include(work_log_id: log.id, revision_number: 2)
    end
  end

  describe "CSV" do
    it "neutralizes formulas behind leading spaces and control characters, and lists what wasn't counted" do
      tax_hours(13, 2, work_date: Date.new(2026, 12, 2))
      tax_hours(14, 1, work_date: Date.new(2026, 12, 2))
      WorkHourRow.where(tax_user_id: 14).update_all(email: " \x01=HYPERLINK(\"http://x\")")
      tax_hours(12, 5, work_date: Date.new(2026, 12, 9))
      switch_date!(Date.new(2026, 12, 8), subject_kind: "tax_user", tax_user_id: 12)

      rows = CSV.parse(ClientProfitability::CsvExport.new(report).generate)
      person = rows.find { |row| row[0] == "Person" && row[2].to_s.include?("HYPERLINK") }
      expect(person[2]).to start_with("'")
      expect(rows).to include([ "Coverage", "December 2026: Changing over" ])
      expect(rows.find { |row| row[0] == "Not counted" }).to include("Tax hours dated on or after this person's switch to Payroll time", "5.00")
    end
  end
end
