# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.8a, SPEC.md §6 item 4: the
# retention date and the database lock on the tables certified payroll owns,
# checked with raw SQL. The lock compares the database's UTC date, so
# "before" and "after" the date come from pay and completion dates set far in
# the future or the past, never from the clock.
RSpec.describe "Certified payroll retention lock (CP-1.8a)" do
  let(:company) { create(:company, demo: true) }
  let(:actor) { create(:user, company: company) }
  let(:signer) { create(:user, company: company, organization: company.organization) }
  let(:employee) { create(:employee, company: company) }
  let(:project) { CertifiedPayrollProject.create!(company: company, code: "PROJ-A", name: "Project A", contractor_role: "prime", created_by: actor) }

  def sql(statement)
    ApplicationRecord.connection.execute(statement)
  end

  def value(statement)
    ApplicationRecord.connection.select_value(statement)
  end

  def refused(pattern)
    expect { ApplicationRecord.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  def period!(pay_date, committed: true, start: pay_date - 12)
    traits = committed ? [ :committed ] : []
    create(:pay_period, *traits, company: company, start_date: start, end_date: start + 6, pay_date: pay_date)
  end

  def report!(period, number: 1, target: project)
    raw_certified_report!(company: company, project: target, actor: actor, week: period.start_date, number: number, pay_period: period)
  end

  def complete!(target, on)
    target.update_columns(prime_contract_completed_on: on)
  end

  def until_of(record)
    value("SELECT retention_locked_until FROM #{record.class.table_name} WHERE id = #{record.id}")&.then { |date| Date.parse(date.to_s) }
  end

  def layer!
    CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2000, 1, 1), created_by: actor)
  end

  def wd!(layer = layer!)
    CertifiedPayrollWageDetermination.create!(company: company, project: project, project_regime: layer, wd_number: "GU1", modification_number: "0",
      wd_source_type: "sam_dba", effective_on: Date.new(2000, 1, 2), created_by: actor)
  end

  def time_entry!(period, target: project)
    suffix = SecureRandom.hex(3)
    classification = CertifiedPayrollClassification.create!(company: company, code: "LAB-#{suffix}", name: "Laborer #{suffix}", created_by: actor) if target
    period.update_columns(status: "draft", committed_at: nil)
    CertifiedPayrollTimeEntry.create!(company: company, pay_period: period, employee: employee, work_date: period.start_date + 1,
      workweek_started_on: period.start_date, sequence_in_day: 1, hours_worked: 8, source_type: "manual_entry", entered_by: actor,
      project: target, classification: classification)
  end

  def signed!(report)
    report.update!(status: "ready_for_signature", ready_at: Time.current, ready_by: actor)
    raw_signature!(report: report, official: designate_official!(company, signer, actor: actor))
  end

  # The hours lock (CP-1.1) refuses any change on a committed period before the retention lock is reached;
  # set it aside inside this example's transaction to reach the retention lock itself.
  def without_hours_lock
    sql("ALTER TABLE certified_payroll_time_entries DISABLE TRIGGER certified_payroll_time_entries_guard")
    yield
  ensure
    sql("ALTER TABLE certified_payroll_time_entries ENABLE TRIGGER certified_payroll_time_entries_guard")
  end

  describe "the retention date" do
    it "is NULL (held indefinitely) while the project has no prime contract completion date" do
      report = report!(period!(Date.new(2026, 6, 19)))
      expect(until_of(report)).to be_nil
      expect(until_of(project)).to be_nil
    end

    it "is max(pay date + 6 years, completion + 3 years), on the report and its project, and follows the completion date" do
      report = report!(period!(Date.new(2026, 6, 19)))

      complete!(project, Date.new(2027, 3, 1))
      expect(until_of(report)).to eq(Date.new(2032, 6, 19))
      expect(until_of(project)).to eq(Date.new(2032, 6, 19))

      complete!(project, Date.new(2031, 12, 31))
      expect(until_of(report)).to eq(Date.new(2034, 12, 31))
      expect(until_of(project)).to eq(Date.new(2034, 12, 31))

      complete!(project, nil)
      expect([ until_of(report), until_of(project) ]).to eq([ nil, nil ])
    end

    it "takes the latest pay date of a report's pay periods, and the project takes its latest report" do
      complete!(project, Date.new(2026, 7, 1))
      first = report!(period!(Date.new(2026, 6, 19)))
      expect(until_of(project)).to eq(Date.new(2032, 6, 19))

      later = period!(Date.new(2026, 8, 7), start: Date.new(2026, 7, 26))
      second = report!(later, number: 2)
      expect(until_of(first)).to eq(Date.new(2032, 6, 19))
      expect(until_of(second)).to eq(Date.new(2032, 8, 7))
      expect(until_of(project)).to eq(Date.new(2032, 8, 7))

      extra = period!(Date.new(2026, 9, 4), start: Date.new(2026, 7, 26))
      sql("UPDATE certified_payroll_reports SET source_pay_period_ids = ARRAY[#{later.id}, #{extra.id}]::bigint[] WHERE id = #{second.id}")
      expect(until_of(second)).to eq(Date.new(2032, 9, 4))
      expect(until_of(project)).to eq(Date.new(2032, 9, 4))
    end

    it "uses the week ending date for a No Work report, which has no pay date" do
      complete!(project, Date.new(2026, 7, 1))
      report = raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2026, 6, 7))
      expect(until_of(report)).to eq(Date.new(2032, 6, 13))
    end

    it "can't be written by the application: the triggers recompute it on every write" do
      complete!(project, Date.new(2027, 3, 1))
      report = report!(period!(Date.new(2026, 6, 19)))
      sql("UPDATE certified_payroll_reports SET retention_locked_until = '2000-01-01' WHERE id = #{report.id}")
      sql("UPDATE certified_payroll_projects SET retention_locked_until = '2000-01-01' WHERE id = #{project.id}")
      expect([ until_of(report), until_of(project) ]).to eq([ Date.new(2032, 6, 19), Date.new(2032, 6, 19) ])
      other = CertifiedPayrollProject.create!(company: company, code: "PROJ-B", name: "Project B", contractor_role: "prime", created_by: actor,
        retention_locked_until: Date.new(2000, 1, 1))
      expect(until_of(other)).to be_nil
    end
  end

  describe "before the lock date" do
    it "refuses DELETE of a report, its signature, the project and a wage determination (indefinite hold)" do
      report = report!(period!(Date.new(2026, 6, 19)))
      signature = signed!(report)
      wd = wd!

      refused(/certified_retention_locked: this Statement of Compliance signature .* no prime contract completion date/) do
        sql("DELETE FROM certified_payroll_signatures WHERE id = #{signature.id}")
      end
      refused(/certified_retention_locked: this certified payroll report/) { sql("DELETE FROM certified_payroll_reports WHERE id = #{report.id}") }
      refused(/certified_retention_locked: this wage determination/) { sql("DELETE FROM certified_payroll_wage_determinations WHERE id = #{wd.id}") }
      refused(/certified_retention_locked: this certified payroll project/) { sql("DELETE FROM certified_payroll_projects WHERE id = #{project.id}") }
    end

    it "refuses DELETE until a dated lock passes, naming the date" do
      complete!(project, Date.new(2027, 3, 1))
      report = report!(period!(Date.new(2026, 6, 19)))
      signature = signed!(report)
      wd = wd!
      refused(/kept until 2032-06-19/) { sql("DELETE FROM certified_payroll_signatures WHERE id = #{signature.id}") }
      refused(/kept until 2032-06-19/) { sql("DELETE FROM certified_payroll_reports WHERE id = #{report.id}") }
      refused(/kept until 2032-06-19/) { sql("DELETE FROM certified_payroll_wage_determinations WHERE id = #{wd.id}") }
      refused(/kept until 2032-06-19/) { sql("DELETE FROM certified_payroll_projects WHERE id = #{project.id}") }
    end

    it "refuses DELETE of hours on a committed payroll, covered or private, and leaves hours on an open payroll alone" do
      complete!(project, Date.new(2027, 3, 1))
      period = period!(Date.new(2026, 6, 19))
      covered = time_entry!(period)
      period.update_columns(status: "committed", committed_at: Time.current)
      without_hours_lock do
        refused(/certified_retention_locked: this certified time entry is a certified payroll record kept until 2032-06-19/) do
          sql("DELETE FROM certified_payroll_time_entries WHERE id = #{covered.id}")
        end
      end

      private_period = period!(Date.new(2026, 7, 3), start: Date.new(2026, 6, 21))
      private_entry = time_entry!(private_period, target: nil)
      private_period.update_columns(status: "committed", committed_at: Time.current)
      without_hours_lock do
        refused(/kept until 2032-07-03/) { sql("DELETE FROM certified_payroll_time_entries WHERE id = #{private_entry.id}") }
      end

      open_period = period!(Date.new(2026, 7, 17), committed: false, start: Date.new(2026, 7, 5))
      open_entry = time_entry!(open_period)
      sql("DELETE FROM certified_payroll_time_entries WHERE id = #{open_entry.id}")
      expect(CertifiedPayrollTimeEntry.exists?(open_entry.id)).to be(false)
    end

    it "refuses TRUNCATE on every protected table" do
      CertifiedPayrollRetentionGuards::RETAINED_TABLES.each do |table|
        refused(/certified_retention_truncate|kept|never deleted|cannot be truncated|immutable|referenced in a foreign key/) { sql("TRUNCATE #{table}") }
        expect(value(<<~SQL)).to eq(2), table
          SELECT count(*) FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_proc p ON p.oid = t.tgfoid
          WHERE c.relname = '#{table}' AND p.proname = 'enforce_certified_payroll_retention' AND t.tgenabled = 'O'
            AND t.tgname IN ('#{CertifiedPayrollRetentionGuards.lock_trigger(table)}', '#{CertifiedPayrollRetentionGuards.truncate_trigger(table)}')
        SQL
      end
      # The function itself refuses TRUNCATE whatever table its trigger is on.
      sql("CREATE TEMP TABLE retention_truncate_probe (id bigint)")
      sql("CREATE TRIGGER probe BEFORE TRUNCATE ON retention_truncate_probe FOR EACH STATEMENT EXECUTE FUNCTION enforce_certified_payroll_retention()")
      refused(/certified_retention_truncate: retention_truncate_probe can't be truncated/) { sql("TRUNCATE retention_truncate_probe") }
    end

    it "holds a row on an unknown table (fail closed)" do
      sql("CREATE TEMP TABLE retention_delete_probe (id bigint)")
      sql("INSERT INTO retention_delete_probe VALUES (1)")
      sql("CREATE TRIGGER probe BEFORE DELETE ON retention_delete_probe FOR EACH ROW EXECUTE FUNCTION enforce_certified_payroll_retention()")
      refused(/certified_retention_unknown/) { sql("DELETE FROM retention_delete_probe") }
    end
  end

  # SPEC §6 item 4 protects a record until its date. After it, the retention
  # lock lets a DELETE through; each table's own guards still apply.
  describe "after the lock date" do
    let(:old_period) { period!(Date.new(2001, 1, 19), start: Date.new(2001, 1, 7)) }

    before { complete!(project, Date.new(2001, 6, 30)) }

    it "lets a signature, its report, a wage determination and then the project be deleted" do
      report = report!(old_period)
      signature = signed!(report)
      wd = wd!
      expect(until_of(report)).to eq(Date.new(2007, 1, 19))

      sql("DELETE FROM certified_payroll_signatures WHERE id = #{signature.id}")
      sql("DELETE FROM certified_payroll_reports WHERE id = #{report.id}")
      sql("DELETE FROM certified_payroll_wage_determinations WHERE id = #{wd.id}")
      sql("DELETE FROM certified_payroll_project_regimes WHERE project_id = #{project.id}")
      sql("DELETE FROM certified_payroll_projects WHERE id = #{project.id}")
      expect(CertifiedPayrollProject.exists?(project.id)).to be(false)
    end

    it "lets hours go past the retention lock, while the hours lock still keeps a committed payroll" do
      entry = time_entry!(old_period)
      old_period.update_columns(status: "committed", committed_at: Time.current)
      refused(/certified hours are locked/) { sql("DELETE FROM certified_payroll_time_entries WHERE id = #{entry.id}") }
      without_hours_lock { sql("DELETE FROM certified_payroll_time_entries WHERE id = #{entry.id}") }
      expect(CertifiedPayrollTimeEntry.exists?(entry.id)).to be(false)
    end

    it "still refuses TRUNCATE" do
      report!(old_period)
      refused(/certified_retention_truncate|kept|referenced in a foreign key/) { sql("TRUNCATE certified_payroll_reports") }
    end
  end

  # Review round 1 (cross-family): dates fail closed, follow pay date
  # corrections and commits, use the UTC date, and keep whole report chains.
  describe "dates that fail closed and stay current" do
    def days(statement) = value(statement)&.then { |date| Date.parse(date.to_s) }

    it "lands N years after Feb 29 on Mar 1 when that year has none" do
      expect(days("SELECT certified_payroll_years_after('2028-02-29', 6)")).to eq(Date.new(2034, 3, 1))
      expect(days("SELECT certified_payroll_years_after('2029-02-28', 3)")).to eq(Date.new(2032, 2, 28))
      expect(days("SELECT certified_payroll_years_after('2024-02-29', 4)")).to eq(Date.new(2028, 2, 29))
      expect(days("SELECT certified_payroll_retention_until('2028-02-29', '2020-01-01')")).to eq(Date.new(2034, 3, 1))
    end

    it "gives no date when the pay date is missing, or any source pay period can't be read" do
      expect(value("SELECT certified_payroll_retention_until(NULL, '2027-03-01')")).to be_nil
      complete!(project, Date.new(2027, 3, 1))
      period = period!(Date.new(2026, 6, 19))
      report = report!(period)
      expect(until_of(report)).to eq(Date.new(2032, 6, 19))

      foreign = create(:pay_period, :committed, company: create(:company, demo: true), start_date: Date.new(2026, 6, 7),
        end_date: Date.new(2026, 6, 13), pay_date: Date.new(2026, 6, 19))
      [ "#{period.id}, #{period.id + 10_000_000}", "#{period.id}, #{foreign.id}" ].each do |ids|
        sql("UPDATE certified_payroll_reports SET source_pay_period_ids = ARRAY[#{ids}]::bigint[] WHERE id = #{report.id}")
        expect([ until_of(report), until_of(project) ]).to eq([ nil, nil ]), ids
      end
      expect(value("SELECT certified_payroll_report_pay_date(#{company.id}, ARRAY[]::bigint[], '2026-06-13')").to_s).to eq("2026-06-13")
      expect(value("SELECT certified_payroll_report_pay_date(#{company.id}, ARRAY[#{period.id}, NULL]::bigint[], '2026-06-13')")).to be_nil
    end

    it "gives a project with no reports and no committed hours completion + 3 years, and its committed hours' pay date otherwise" do
      complete!(project, Date.new(2027, 3, 1))
      expect(until_of(project)).to eq(Date.new(2030, 3, 1))
      period = period!(Date.new(2026, 6, 19))
      time_entry!(period)
      expect(until_of(project)).to eq(Date.new(2030, 3, 1))
      period.update_columns(status: "committed", committed_at: Time.current)
      expect(until_of(project)).to eq(Date.new(2032, 6, 19))
      wd = wd!
      refused(/kept until 2032-06-19/) { sql("DELETE FROM certified_payroll_wage_determinations WHERE id = #{wd.id}") }
    end

    it "follows a pay date correction on the reports built from the pay period and on their project" do
      complete!(project, Date.new(2027, 3, 1))
      period = period!(Date.new(2026, 6, 19))
      report = report!(period)
      other = report!(period!(Date.new(2026, 7, 3), start: Date.new(2026, 6, 21)), number: 2)
      sql("UPDATE pay_periods SET pay_date = '2026-07-10' WHERE id = #{period.id}")
      expect([ until_of(report), until_of(other), until_of(project) ]).to eq([ Date.new(2032, 7, 10), Date.new(2032, 7, 3), Date.new(2032, 7, 10) ])
      sql("UPDATE pay_periods SET pay_date = '2026-06-19' WHERE id = #{period.id}")
      expect([ until_of(report), until_of(project) ]).to eq([ Date.new(2032, 6, 19), Date.new(2032, 7, 3) ])
    end

    it "leaves projects alone when a pay period that was never committed changes its pay date" do
      complete!(project, Date.new(2027, 3, 1))
      period = period!(Date.new(2026, 6, 19))
      time_entry!(period)
      before = value("SELECT ctid::text FROM certified_payroll_projects WHERE id = #{project.id}")
      sql("UPDATE pay_periods SET pay_date = '2026-06-26' WHERE id = #{period.id}")
      expect(value("SELECT ctid::text FROM certified_payroll_projects WHERE id = #{project.id}")).to eq(before)
      expect(until_of(project)).to eq(Date.new(2030, 3, 1))
    end

    it "locks the projects in id order before it touches any report when a pay period changes" do
      source = value("SELECT prosrc FROM pg_proc WHERE proname = 'refresh_certified_payroll_pay_period_retention'")
      lock = source.index("FOR UPDATE")
      expect(lock).to be < source.index("UPDATE #{ApplicationRecord.connection.quote_table_name(ApplicationRecord.connection.current_schema)}.certified_payroll_reports")
      expect(source[0...lock]).to match(/ORDER BY id\s*$/)
      expect(source).to include("source_pay_period_ids @> ARRAY[NEW.id]")
      expect(value("SELECT indexdef FROM pg_indexes WHERE indexname = 'idx_certified_reports_source_pay_periods'")).to include("USING gin (source_pay_period_ids)")
    end

    it "compares the UTC date, whatever TimeZone the session sets" do
      today = Date.parse(value("SELECT (now() AT TIME ZONE 'UTC')::date").to_s)
      completion = today << 36
      skip "no date lands exactly 3 years after #{completion}" unless completion >> 36 == today
      complete!(project, completion)
      report = report!(period!(Date.new(2001, 1, 19), start: Date.new(2001, 1, 7)))
      expect(until_of(report)).to eq(today)
      %w[Etc/GMT-14 Etc/GMT+12 UTC].each do |zone|
        ApplicationRecord.transaction(requires_new: true) do
          sql("SET LOCAL TimeZone = #{ApplicationRecord.connection.quote(zone)}")
          refused(/kept until #{today.iso8601}/) { sql("DELETE FROM certified_payroll_reports WHERE id = #{report.id}") }
        end
      end
      expect(value("SELECT prosrc FROM pg_proc WHERE proname = 'enforce_certified_payroll_retention'")).not_to include("CURRENT_DATE")
    end

    it "keeps a superseded report's signature as long as its revision, and an earlier report's as long as a late report after it" do
      complete!(project, Date.new(2001, 6, 30))
      old = period!(Date.new(2001, 1, 19), start: Date.new(2001, 1, 7))
      original = report!(old)
      signature = signed!(original)
      late_period = period!(Date.new(2026, 6, 19))
      late = raw_certified_report!(company: company, project: project, actor: actor, week: Date.new(2001, 1, 14), number: 2,
        pay_period: late_period, late_after_report: original)
      expect([ until_of(original), until_of(late) ]).to eq([ Date.new(2007, 1, 19), Date.new(2032, 6, 19) ])
      refused(/Statement of Compliance signature is a certified payroll record kept until 2032-06-19/) do
        sql("DELETE FROM certified_payroll_signatures WHERE id = #{signature.id}")
      end
      expect(value("SELECT certified_payroll_report_chain_until(#{original.id}, #{company.id})").to_s).to eq("2032-06-19")
      expect(value("SELECT certified_payroll_report_chain_until(#{original.id + 10_000_000}, #{company.id})")).to be_nil
    end

    it "locks the project row FOR UPDATE when it sets a report's date, the lock the project refresh takes" do
      expect(value("SELECT prosrc FROM pg_proc WHERE proname = 'set_certified_payroll_report_retention'")).to match(/FOR UPDATE;/)
      expect(value("SELECT prosrc FROM pg_proc WHERE proname = 'set_certified_payroll_report_retention'")).not_to match(/FOR SHARE/)
    end
  end

  describe "a wage determination named by frozen payroll lines" do
    let(:setup) { certified_setup! }
    let(:company) { setup.fetch(:company) }
    let(:admin) { setup.fetch(:admin) }

    it "can't be deleted while the lines exist, whatever the project's date" do
      open_certified_switch!(company, admin)
      j2 = j2_setup!(company, admin)
      worker = joaquin!(company)
      run = weekly_run!(company)
      certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, j2.fetch(:project), j2.fetch(:carpenter) ] ])
      item = certified_calculate!(run, worker)
      wd_id = item.certified_lines.in_line_order.first.wage_determination_ids.first
      expect(wd_id).to be_present
      j2.fetch(:project).update_columns(prime_contract_completed_on: Date.new(2001, 6, 30))
      refused(/this wage determination is named by frozen certified payroll lines/) do
        sql("DELETE FROM certified_payroll_wage_determinations WHERE id = #{wd_id}")
      end
    end
  end

  it "is installed and verified by DatabaseIntegrity" do
    expect(DatabaseIntegrity.verify!).to be(true)
    snapshot = DatabaseIntegrity.snapshot_sql
    CertifiedPayrollRetentionGuards::RETAINED_TABLES.each do |table|
      expect(snapshot).to include("CREATE TRIGGER #{CertifiedPayrollRetentionGuards.lock_trigger(table)}")
      expect(snapshot).to include("CREATE TRIGGER #{CertifiedPayrollRetentionGuards.truncate_trigger(table)}")
    end
    expect(DatabaseIntegrity::FUNCTION_ATTRIBUTES).to include(*CertifiedPayrollRetentionGuards::FUNCTION_NAMES)
  end
end
