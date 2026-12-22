# frozen_string_literal: true

require "rails_helper"
require "rake"

# The AIRE kiosk PIN import (Timekeeping::KioskLegacyPins.import! and its
# rake task). Digests and hashes are generated in the test; none is real.
RSpec.describe "kiosk_legacy_pins tasks" do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Import Test Co") }
  let(:other_company) { create(:company, name: "Other Import Co") }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization) }
  let(:source) { create(:time_tracking_source, company: company, source_type: "aire_services", name: "AIRE") }
  let(:employee_a) { create(:employee, company: company, first_name: "Test", last_name: "Alpha") }
  let(:employee_b) { create(:employee, company: company, first_name: "Test", last_name: "Bravo") }
  let(:employee_gone) { create(:employee, company: company, first_name: "Test", last_name: "Gone", status: "inactive") }
  let(:env_keys) { %w[COMPANY_ID FILE ACTOR_USER_ID EXPIRES_AT APPLY SOURCE_ID] }
  let(:key) { SecureRandom.hex(64) }

  before { Rails.application.load_tasks unless Rake::Task.task_defined?("kiosk_legacy_pins:import") }

  around do |example|
    saved = (env_keys + [ Timekeeping::KioskLegacyPins::ENV_NAME ]).index_with { |name| ENV[name] }
    ENV[Timekeeping::KioskLegacyPins::ENV_NAME] = key
    travel_to(Time.utc(2026, 12, 22, 5)) { example.run }
  ensure
    saved.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end

  def digest(pin) = BCrypt::Password.create(pin, cost: BCrypt::Engine::MIN_COST)
  def lookup(pin) = OpenSSL::HMAC.hexdigest("SHA256", key, pin)

  def map!(aire_id, employee)
    TenantScope.with_company(company.id) do
      TimeTrackingEmployeeMapping.create!(company: company, time_tracking_source: source, employee: employee, source_user_id: aire_id)
    end
  end

  def run_task(name, **settings)
    env_keys.each { |name_| ENV.delete(name_) }
    settings.each { |name_, value| ENV[name_.to_s] = value.to_s }
    Rake::Task[name].reenable
    out, err = StringIO.new, StringIO.new
    aborted = false
    original = [ $stdout, $stderr ]
    $stdout, $stderr = out, err
    begin
      Rake::Task[name].invoke
    rescue SystemExit
      aborted = true
    ensure
      $stdout, $stderr = original
    end
    [ out.string, err.string, aborted ]
  end

  def stored
    TenantScope.with_company(company.id) { TimekeepingKioskLegacyPin.where(company_id: company.id).order(:source_user_id).to_a }
  end

  it "dry-runs, then saves mapped eligible workers, printing counts and never a digest" do
    map!("11", employee_a)
    map!("12", employee_b)
    map!("13", employee_gone)
    rows = [
      [ "11", digest("4826"), lookup("4826") ],
      [ "12", digest("73915048"), lookup("73915048") ],
      [ "13", digest("5172"), lookup("5172") ],
      [ "99", digest("6043"), lookup("6043") ],
      [ "14", "not-a-digest", lookup("1357") ],
      [ "11", digest("2468"), lookup("2468") ]
    ]
    file = Tempfile.new([ "aire-pins", ".csv" ])
    file.write("aire_user_id,kiosk_pin_digest,kiosk_pin_lookup_hash\n#{rows.map { |row| row.join(',') }.join("\n")}\n")
    file.flush
    settings = { COMPANY_ID: company.id, FILE: file.path, ACTOR_USER_ID: admin.id, EXPIRES_AT: "2027-02-15T00:00:00+10:00" }

    out, _err, aborted = run_task("kiosk_legacy_pins:import", **settings)
    expect(aborted).to be(false)
    result = JSON.parse(out.lines.first)
    expect(result).to include("imported" => 2, "unmapped" => 1, "ineligible" => 1, "invalid_lines" => [ 6 ],
      "duplicate_lines" => [ 7 ], "dry_run" => true, "key_configured" => true)
    expect(stored).to be_empty
    rows.each { |row| expect(out).not_to include(row[1], row[2]) }

    out, _err, aborted = run_task("kiosk_legacy_pins:import", **settings, APPLY: "true")
    expect(aborted).to be(false)
    expect(out).to include("Saved.")
    expect(stored.map { |row| [ row.source_user_id, row.employee_id, row.source ] })
      .to eq([ [ "11", employee_a.id, "aire_services" ], [ "12", employee_b.id, "aire_services" ] ])
    expect(stored.first.expires_at).to eq(Time.utc(2027, 2, 14, 14))
    expect(stored.first.inspect).not_to include(stored.first.pin_digest)
    expect(stored.first.as_json.keys).not_to include("pin_digest", "lookup_hash")
    audit = TenantScope.with_company(company.id) { AuditLog.find_by!(company_id: company.id, action: "timekeeping_kiosk#legacy_pins_imported") }
    expect(audit.metadata.to_json).not_to include(rows[0][1], rows[0][2])

    status_out, = run_task("kiosk_legacy_pins:status", COMPANY_ID: company.id)
    expect(JSON.parse(status_out)).to include("waiting_count" => 2, "key_configured" => true)

    # A second import replaces the stored rows rather than adding to them.
    out, = run_task("kiosk_legacy_pins:import", **settings, APPLY: "true")
    expect(JSON.parse(out.lines.first)).to include("imported" => 2, "replaced" => 2)
    expect(stored.size).to eq(2)

    expire_out, = run_task("kiosk_legacy_pins:expire", COMPANY_ID: company.id, ACTOR_USER_ID: admin.id)
    expect(JSON.parse(expire_out)).to eq("deleted_count" => 2)
    expect(stored).to be_empty
  ensure
    file&.close!
  end

  it "skips workers who already sign in with a Payroll PIN" do
    map!("11", employee_a)
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.create!(company: company, employee: employee_a, subject_kind: "employee")
      TimekeepingKioskWorkerCredential.create!(company: company, clock_subject: subject, employee: employee_a, worker_code: "1001",
        pin_verifier: Timekeeping::KioskPinVerifier.hash_pin("593027"), status: "active", configured_by_user: admin,
        configured_at: Time.current, pin_lookup_key_version: 1,
        pin_lookup_digest: Timekeeping::KioskPinLookup.compute("593027", company_id: company.id))
    end
    csv = "aire_user_id,kiosk_pin_digest,kiosk_pin_lookup_hash\n11,#{digest('4826')},#{lookup('4826')}\n"
    result = TenantScope.with_company(company.id) do
      Timekeeping::KioskLegacyPins.import!(company: company, csv: csv, actor: admin, expires_at: 30.days.from_now)
    end
    expect(result).to include(imported: 0, has_payroll_pin: 1, payroll_pin_count: 1)
    expect(stored).to be_empty
  end

  it "refuses an import that would take PIN only past its seat limit, before replacing any row" do
    stub_const("Timekeeping::KioskSettings::PIN_ONLY_LIMIT", 2)
    map!("11", employee_a)
    map!("12", employee_b)
    employee_c = create(:employee, company: company, first_name: "Test", last_name: "Charlie")
    map!("13", employee_c)
    one = "aire_user_id,kiosk_pin_digest,kiosk_pin_lookup_hash\n11,#{digest('4826')},#{lookup('4826')}\n"
    TenantScope.with_company(company.id) do
      Timekeeping::KioskLegacyPins.import!(company: company, csv: one, actor: admin, expires_at: 30.days.from_now)
    end
    expect(stored.map(&:source_user_id)).to eq([ "11" ])

    three = one + "12,#{digest('73915048')},#{lookup('73915048')}\n13,#{digest('5172')},#{lookup('5172')}\n"
    expect do
      TenantScope.with_company(company.id) do
        Timekeeping::KioskLegacyPins.import!(company: company, csv: three, actor: admin, expires_at: 30.days.from_now)
      end
    end.to raise_error(Timekeeping::KioskLegacyPins::ImportError, /3 workers.*at most 2/)
    # The earlier rows are untouched and nothing was audited for the refused import.
    expect(stored.map(&:source_user_id)).to eq([ "11" ])
    expect(TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#legacy_pins_imported").count }).to eq(1)
    # Two fit.
    two = one + "12,#{digest('73915048')},#{lookup('73915048')}\n"
    result = TenantScope.with_company(company.id) do
      Timekeeping::KioskLegacyPins.import!(company: company, csv: two, actor: admin, expires_at: 30.days.from_now)
    end
    expect(result).to include(imported: 2, replaced: 1)
  end

  it "refuses a bad header, a window past 120 days, another company's source, and a missing actor" do
    csv = "user,digest\n1,x\n"
    expect do
      TenantScope.with_company(company.id) do
        Timekeeping::KioskLegacyPins.import!(company: company, csv: csv, actor: admin, expires_at: 30.days.from_now, source: source)
      end
    end.to raise_error(Timekeeping::KioskLegacyPins::ImportError, /header/)

    good = "aire_user_id,kiosk_pin_digest,kiosk_pin_lookup_hash\n"
    expect do
      TenantScope.with_company(company.id) do
        Timekeeping::KioskLegacyPins.import!(company: company, csv: good, actor: admin, expires_at: 121.days.from_now, source: source)
      end
    end.to raise_error(Timekeeping::KioskLegacyPins::ImportError, /120 days/)

    other_source = create(:time_tracking_source, company: other_company, source_type: "aire_services", name: "AIRE other")
    expect do
      TenantScope.with_company(company.id) do
        Timekeeping::KioskLegacyPins.import!(company: company, csv: good, actor: admin, expires_at: 30.days.from_now, source: other_source)
      end
    end.to raise_error(Timekeeping::KioskLegacyPins::ImportError, /not this company/)

    _out, err, aborted = run_task("kiosk_legacy_pins:import", COMPANY_ID: company.id, FILE: __FILE__, EXPIRES_AT: "2027-01-30T00:00:00Z")
    expect(aborted).to be(true)
    expect(err).to include("ACTOR_USER_ID is required")
  end

  it "counts a worker with a disabled kiosk credential as ineligible and accepts a header with spaces" do
    map!("11", employee_a)
    map!("12", employee_b)
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.create!(company: company, employee: employee_a, subject_kind: "employee")
      TimekeepingKioskWorkerCredential.create!(company: company, clock_subject: subject, employee: employee_a, worker_code: "1001",
        pin_verifier: Timekeeping::KioskPinVerifier.unusable_pending_verifier, status: "disabled", configured_by_user: admin,
        configured_at: Time.current, disabled_at: Time.current, disabled_by_user: admin)
    end
    csv = " aire_user_id , kiosk_pin_digest ,kiosk_pin_lookup_hash \n11,#{digest('4826')},#{lookup('4826')}\n" \
          "12,#{digest('7391')},#{lookup('7391')}\n"
    result = TenantScope.with_company(company.id) do
      Timekeeping::KioskLegacyPins.import!(company: company, csv: csv, actor: admin, expires_at: 30.days.from_now)
    end
    expect(result).to include(imported: 1, ineligible: 1)
    expect(stored.map(&:employee_id)).to eq([ employee_b.id ])
  end

  it "refuses an actor who is inactive or can't access the company" do
    outsider = create(:user, role: :org_admin, company: other_company, organization: other_company.organization)
    inactive = create(:user, role: :org_admin, company: company, organization: company.organization)
    inactive.update_columns(active: false)
    [ [ outsider, "can't access" ], [ inactive, "not an active user" ] ].each do |user, message|
      _out, err, aborted = run_task("kiosk_legacy_pins:expire", COMPANY_ID: company.id, ACTOR_USER_ID: user.id)
      expect(aborted).to be(true)
      expect(err).to include(message)
    end
  end

  it "says the rows stay inert when the key is not set here" do
    ENV.delete(Timekeeping::KioskLegacyPins::ENV_NAME)
    map!("11", employee_a)
    file = Tempfile.new([ "aire-pins", ".csv" ])
    file.write("aire_user_id,kiosk_pin_digest,kiosk_pin_lookup_hash\n11,#{digest('4826')},#{lookup('4826')}\n")
    file.flush
    out, = run_task("kiosk_legacy_pins:import", COMPANY_ID: company.id, FILE: file.path, ACTOR_USER_ID: admin.id,
      EXPIRES_AT: "2027-02-15T00:00:00+10:00")
    expect(out).to include("is not set here")
    expect(JSON.parse(out.lines.first)).to include("imported" => 1, "key_configured" => false)
  ensure
    file&.close!
  end

  describe "a corrected AIRE mapping" do
    def import_two!
      map!("11", employee_a)
      map!("12", employee_b)
      csv = "aire_user_id,kiosk_pin_digest,kiosk_pin_lookup_hash\n11,#{digest('4826')},#{lookup('4826')}\n12,#{digest('5172')},#{lookup('5172')}\n"
      TenantScope.with_company(company.id) do
        Timekeeping::KioskLegacyPins.import!(company: company, csv: csv, actor: admin, expires_at: 30.days.from_now)
      end
    end

    def mapping(aire_id)
      TenantScope.with_company(company.id) { TimeTrackingEmployeeMapping.find_by!(company_id: company.id, source_user_id: aire_id) }
    end

    def audits
      TenantScope.with_company(company.id) do
        AuditLog.where(company_id: company.id, action: Timekeeping::KioskLegacyPins::MAPPING_CHANGED_ACTION).order(:id).to_a
      end
    end

    it "expires that identity's waiting PIN in the same transaction, under the kiosk lock" do
      import_two!
      employee_c = create(:employee, company: company, first_name: "Test", last_name: "Charlie")
      expect(Timekeeping::KioskLockout).to receive(:acquire!).with(company.id).once.and_call_original
      TenantScope.with_company(company.id) { mapping("11").update!(employee: employee_c) }

      expect(stored.map(&:source_user_id)).to eq([ "12" ])
      expect(audits.map { |row| row.metadata.slice("legacy_employee_id", "trigger") })
        .to eq([ { "legacy_employee_id" => employee_a.id, "trigger" => "mapping_change" } ])
      expect(audits.first.metadata.to_json).not_to include(lookup("4826"))
    end

    it "rolls the expiry back with a mapping change that fails" do
      import_two!
      employee_c = create(:employee, company: company, first_name: "Test", last_name: "Charlie")
      TenantScope.with_company(company.id) do
        TimeTrackingEmployeeMapping.transaction do
          mapping("11").update!(employee: employee_c)
          raise ActiveRecord::Rollback
        end
      end
      expect(stored.map(&:source_user_id)).to eq(%w[11 12])
    end

    it "expires it when the mapping is removed, and keeps it when only other fields change" do
      import_two!
      TenantScope.with_company(company.id) do
        mapping("11").update!(source_display_name: "Renamed")
        mapping("12").destroy!
      end
      expect(stored.map(&:source_user_id)).to eq([ "11" ])
      expect(audits.size).to eq(1)
    end

    it "re-checks the mapping that sign-in trusts" do
      import_two!
      row = stored.first
      expect(TenantScope.with_company(company.id) { Timekeeping::KioskLegacyPins.mapping_current?(row) }).to be(true)
      TenantScope.with_company(company.id) do
        TimeTrackingEmployeeMapping.where(id: mapping("11").id).update_all(employee_id: employee_b.id)
      end
      expect(TenantScope.with_company(company.id) { Timekeeping::KioskLegacyPins.mapping_current?(row) }).to be(false)
    end

    it "reads the mapping under the kiosk lock at import" do
      map!("11", employee_a)
      order = []
      allow(Timekeeping::KioskLockout).to receive(:acquire!).and_wrap_original { |m, *args| order << :lock; m.call(*args) }
      allow(TimeTrackingEmployeeMapping).to receive(:where).and_wrap_original { |m, *args, **kw| order << :mapping; m.call(*args, **kw) }
      csv = "aire_user_id,kiosk_pin_digest,kiosk_pin_lookup_hash\n11,#{digest('4826')},#{lookup('4826')}\n"
      TenantScope.with_company(company.id) do
        Timekeeping::KioskLegacyPins.import!(company: company, csv: csv, actor: admin, expires_at: 30.days.from_now)
      end
      expect(order.first(2)).to eq(%i[lock mapping])
    end
  end
end
