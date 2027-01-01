# frozen_string_literal: true

require "rails_helper"

# What the activity log says about real requests: who, when, from where, and
# every old and new value.
RSpec.describe "Activity log before and after values", type: :request do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, next_check_number: 2001) }
  let(:admin) { create(:user, organization: organization, company: company, role: :admin, name: "Robin Sample") }
  let(:department) { create(:department, company: company, name: "Kitchen") }
  let(:employee) { create(:employee, company: company, department: department, first_name: "Ada", last_name: "Example", middle_name: nil, pay_rate: 15, zip: "96910") }
  let(:headers) { { "X-Company-Id" => company.id.to_s, "User-Agent" => "Spec browser" } }
  let(:actor) { admin }

  before do
    [ company, admin, employee ]
    allow_any_instance_of(ApplicationController).to receive(:current_user) { actor }
  end

  def send_json(verb, path, **params)
    public_send(verb, "/api/v1/admin/#{path}", params: params, headers: headers, as: :json)
    expect(response).to have_http_status(:success), response.body
  end

  def entry(action) = AuditLog.where(action: action).order(:id).last

  def collected(log = AuditLog.order(:id).last) = Array(log.metadata["record_changes"])

  describe "the changes people make" do
    it "says a pay rate's old and new value, with the person, the time, the address and the request" do
      rate = create(:employee_wage_rate, employee: employee, label: "Regular", rate: 15)
      send_json(:patch, "employee_wage_rates/#{rate.id}", employee_wage_rate: { rate: 16, compensation_revision: EmployeeCompensationChangeService.revision(employee.reload) })

      expect(AuditLog.all.flat_map { |log| activity_changes(log.action, id: log.id) }).to include("Pay rate: $15.00 → $16.00")
      expect(AuditLog.where(company: company)).to all(have_attributes(user_id: admin.id, actor_name: "Robin Sample", ip_address: "127.0.0.1",
        user_agent: "Spec browser", request_id: be_present, created_at: be_within(1.minute).of(Time.current)))
    end

    it "says what changed on an employee, naming the department, and never the Social Security number or birth date" do
      other = create(:department, company: company, name: "Front desk")
      send_json(:patch, "employees/#{employee.id}", employee: { department_id: other.id, city: "Dededo", ssn: "900-55-1234", ssn_confirmation: "900-55-1234", date_of_birth: "1991-02-03" })

      expect(activity_changes("employees#update")).to include("Department: Kitchen → Front desk", a_string_matching(/\ACity: .* → Dededo\z/),
        "Social Security number changed", "Date of birth changed")
      expect(AuditLog.all.map { |log| log.attributes.to_json }.join).not_to match(/900-?55-?1234|1991-02-03/)
    end

    it "covers a requested document" do
      requirement = create(:employee_document_requirement, company: company, employee: employee, status: "missing")
      send_json(:patch, "employees/#{employee.id}/document_requirements/#{requirement.id}",
        document_requirement: { status: "waived", review_note: "Spec private note", lock_version: requirement.lock_version })

      expect(activity_changes("employee_document_requirements#update")).to include("Status: Missing → Waived")
      expect(AuditLog.pluck(:metadata).to_json).not_to include("Spec private note")
    end

    it "covers a transmittal and its lines" do
      transmittal = create(:general_transmittal, company: company, title: "First title")
      send_json(:patch, "general_transmittals/#{transmittal.id}", general_transmittal: { title: "Second title", transmittal_date: transmittal.transmittal_date.iso8601,
        items: [ { item_type: "manual", title: "Spec line", amount: 100, position: 0 } ] })

      expect(activity_changes("general_transmittals#update")).to include("Title: First title → Second title", "Title: Spec line", "Amount: 100.00")
    end

    it "covers the client's intake setting" do
      send_json(:patch, "employee_intake_settings", employee_intake_settings: { enabled: true, reason: "Spec intake review", duration_hours: 1 })
      expect(activity_changes("employee_intake_settings#update").join).to match(/intake/i)
    end

    it "covers the printer a person picks, and takes back" do
      profiles = [ "Front office", "Back office" ].map { |name| PrinterProfile.create!(organization: organization, name: name, check_stock_type: "bottom_check", check_offset_x: 0, check_offset_y: 0) }
      send_json(:put, "printer_profile_selections/bottom_check", printer_profile_id: profiles.first.id)
      send_json(:put, "printer_profile_selections/bottom_check", printer_profile_id: profiles.last.id)
      expect(activity_changes("printer_profile_selections#update")).to eq([ "Printer profile: Front office → Back office" ])

      send_json(:delete, "printer_profile_selections/bottom_check")
      expect(activity_changes("printer_profile_selections#destroy")).to include("Printer profile: Back office")
    end

    it "covers several recurring pay items saved at once, each under its own name" do
      rent = PayrollFieldDefinition.create!(company: company, name: "Rent", kind: "deduction", tax_treatment: "post_tax_deduction", category: "rent")
      dues = PayrollFieldDefinition.create!(company: company, name: "Dues", kind: "deduction", tax_treatment: "post_tax_deduction", category: "other")
      kept = EmployeePayrollField.create!(employee: employee, payroll_field_definition: rent, amount: 25)
      send_json(:post, "employees/#{employee.id}/payroll_fields/bulk_update", employee_payroll_fields: [
        { id: kept.id, payroll_field_definition_id: rent.id, amount: 30, active: true }, { payroll_field_definition_id: dues.id, amount: 10, active: true }
      ])

      expect(activity_changes("employee_payroll_fields#bulk_update")).to include("Amount: $25.00 → $30.00", "Amount: $10.00", "Pay item: Dues")
      expect(collected(entry("employee_payroll_fields#bulk_update")).pluck("employee_id").uniq).to eq([ employee.id ])
    end

    it "covers a paycheck's hours, without listing what the calculation then changed" do
      period = create(:pay_period, company: company)
      item = create(:payroll_item, company: company, pay_period: period, employee: employee, hours_worked: 20)
      send_json(:patch, "pay_periods/#{period.id}/payroll_items/#{item.id}", payroll_item: { hours_worked: 26 })

      expect(activity_changes("payroll_items#update")).to include("Regular hours: 20.00 → 26.00")
      expect(collected(entry("payroll_items#update")).flat_map { |change| change["changed_fields"] }).not_to include("net_pay", "gross_pay")
    end

    it "covers check settings" do
      company.update!(auto_create_fit_check: false)
      send_json(:patch, "companies/check_settings", check_offset_x: 0, auto_create_fit_check: true)
      expect(activity_changes("checks#update_check_settings").join(" ")).to match(/fit|income tax/i).and include("No → Yes")
    end

    it "covers a pay schedule" do
      schedule = create(:company_pay_schedule, company: company) if CompanyPaySchedule.where(company: company).none?
      schedule ||= CompanyPaySchedule.where(company: company).last
      with_changes = Current.set(audit_changes: AuditChanges.new, request_id: "spec-1", ip_address: "192.0.2.7") do
        schedule.update!(pay_date_offset_days: schedule.pay_date_offset_days.to_i + 1)
        AuditLog.record!(user: admin, company_id: company.id, action: "pay_schedule_settings#update", record_type: "pay_schedule_settings")
      end
      expect(activity_changes("pay_schedule_settings#update", id: with_changes.id)).to include(a_string_starting_with("Pay date offset days: "))
    end

    it "covers client access, one line per client added or removed" do
      user = create(:user, organization: organization, company: company, role: :accountant)
      other = create(:company, organization: organization, name: "Second Example Client")
      create(:company_assignment, user: user, company: company)
      send_json(:put, "company_assignments/bulk_update", user_id: user.id, company_ids: [ other.id ])

      changes = AuditLog.where(action: "company_assignments#bulk_update").flat_map { |log| collected(log) }
      expect(changes.map { |change| [ change["record_type"], change["event"] ] }).to include([ "CompanyAssignment", "created" ], [ "CompanyAssignment", "deleted" ])
    end

    it "says a paycheck's adjustment changed, and that its notes did, without the notes" do
      period = create(:pay_period, company: company)
      adjustment = { label: "Uniform refund", amount: 10, treatment: PayrollAdjustable::ADJUSTMENT_TREATMENTS.first, active: true }
      item = create(:payroll_item, company: company, pay_period: period, employee: employee, hours_worked: 20, payroll_adjustments: [ adjustment.merge(notes: "Typed first secret") ])
      send_json(:patch, "pay_periods/#{period.id}/payroll_items/#{item.id}", payroll_item: { payroll_adjustments: [ adjustment.merge(amount: 20, notes: "Typed second secret") ] })
      expect(activity_changes("payroll_items#update")).to include(a_string_matching(/\APayroll adjustments: .*10.* → .*20/), "Payroll adjustments notes changed")

      item.reload.update_columns(void_reason: "Typed void secret")
      send_json(:delete, "pay_periods/#{period.id}/payroll_items/#{item.id}")
      expect(AuditLog.pluck(Arel.sql("metadata -> 'record_changes'")).to_json).to include("Uniform refund").and(satisfy { |text| text.exclude?("Typed") })
      get "/api/v1/admin/audit_logs", headers: headers
      expect(response.body).to include("Uniform refund").and(satisfy { |text| text.exclude?("Typed") })
    end

    it "says a loan's notes changed without the notes, in its own before and after values too" do
      loan = EmployeeLoan.create!(company: company, employee: employee, name: "Uniform loan", original_amount: 1_000, current_balance: 1_000, opening_balance: 1_000,
        balance_as_of: "2026-01-01", payment_amount: 20, first_deduction_date: "2026-01-15", status: "active", notes: "Typed first secret")
      log = Current.set(audit_changes: AuditChanges.new, request_id: "spec-loan", ip_address: "192.0.2.7") do
        loan.update!(notes: "Typed second secret", payment_amount: 30)
        AuditLog.record!(user: admin, company_id: company.id, action: "employee_loans#update", record_type: "EmployeeLoan", record_id: loan.id,
          metadata: { changed_fields: %w[notes payment_amount], before_values: loan.saved_changes.except("updated_at").transform_values(&:first), after_values: loan.saved_changes.except("updated_at").transform_values(&:last) })
      end
      expect(activity_changes("employee_loans#update", id: log.id)).to include("Notes changed", a_string_matching(/\APayment amount: .* → \$30\.00\z/))
      get "/api/v1/admin/audit_logs", headers: headers
      expect(response.body).to include("Payment amount").and(satisfy { |text| text.exclude?("Typed") })
    end

    it "keeps what a deleted file and a deleted check were" do
      document = create(:client_document, company: company, uploaded_by: admin, title: "Spec lease")
      send_json(:delete, "client_documents/#{document.id}")
      log = AuditLog.order(:id).last
      expect(activity_changes(log.action).join(" ")).to include("Spec lease")
      expect(log.metadata.to_json).not_to include(document.file_key)

      check = NonEmployeeCheck.create!(company: company, created_by: admin, payable_to: "Spec Vendor", amount: 100, check_type: "vendor")
      send_json(:delete, "non_employee_checks/#{check.id}")
      log = AuditLog.where("action like 'non_employee_checks%'").order(:id).last
      expect(activity_changes(log.action)).to include("Pay to: Spec Vendor", "Amount: $100.00")
    end
  end

  describe "changes and the entry that carries them" do
    def record!(action = "spec#saved", **options)
      AuditLog.record!(user: admin, company_id: company.id, action: action, record_type: "spec", **options)
    end

    # The parts a web request provides, once the records above exist.
    before(:each, :in_request) do
      { audit_changes: AuditChanges.new, request_id: "spec-request", ip_address: "192.0.2.7" }.each { |name, value| Current.public_send("#{name}=", value) }
    end
    after { Current.reset }

    it "drops a change that was rolled back, and keeps the ones saved beside it", :in_request do
      Employee.transaction(requires_new: true) do
        employee.update!(zip: "99999")
        raise ActiveRecord::Rollback
      end
      employee.reload.update!(zip: "96916")
      expect(activity_changes("spec#saved", id: record!.id)).to eq([ "ZIP: 96910 → 96916" ])
    end

    it "drops a savepoint's change when only the savepoint is undone", :in_request do
      Employee.transaction do
        employee.update!(city: "Dededo")
        Employee.transaction(requires_new: true) do
          employee.update!(zip: "99999")
          raise ActiveRecord::Rollback
        end
      end
      expect(record!.metadata.to_json).to include("Dededo").and(satisfy { |json| json.exclude?("99999") })
    end

    it "gives its changes to the next entry when an entry is rolled back by itself", :in_request do
      employee.update!(zip: "96916")
      AuditLog.transaction(requires_new: true) { record!("spec#undone"); raise ActiveRecord::Rollback }
      expect(AuditLog.where(action: "spec#undone")).to be_empty
      expect(activity_changes("spec#saved", id: record!.id)).to eq([ "ZIP: 96910 → 96916" ])
      expect(collected(record!("spec#later"))).to be_empty
    end

    it "reads two saves of one record as one change, and drops one that ends where it began", :in_request do
      employee.update!(zip: "96916", city: "Dededo")
      employee.update!(zip: "96917")
      expect(activity_changes("spec#saved", id: record!.id)).to include("ZIP: 96910 → 96917")
      employee.update!(zip: "96918")
      employee.update!(zip: "96917")
      expect(collected(record!("spec#nothing"))).to be_empty
    end

    it "never puts one client's change in another client's or another firm's entry", :in_request do
      foreign = create(:employee, company: create(:company), first_name: "Foreign", last_name: "Person")
      record!("spec#setup")
      foreign.update!(zip: "77777")
      employee.update!(zip: "96916")
      own = record!
      expect(own.metadata.to_json).not_to include("Foreign", "77777")
      firm_wide = AuditLog.record!(user: admin, organization_id: organization.id, company_id: nil, action: "spec#firm", record_type: "spec")
      expect(firm_wide.metadata.to_json).not_to include("Foreign", "77777")
    end

    it "stops at a size, and says how many it left out", :in_request do
      record!("spec#setup")
      60.times { |index| create(:department, company: company, name: "Department #{index} #{'x' * 150}") }
      log = record!
      expect(log.metadata["record_changes"].size).to be <= AuditChanges::RECORD_LIMIT
      expect(log.metadata["record_changes"].size + log.metadata["record_changes_left_out"]).to eq(60)
      expect(log.metadata.to_json.bytesize).to be < AuditChanges::BYTE_LIMIT + 2.kilobytes
      expect(AuditChangeList.new(log).notes.join).to include("cut short")
    end

    it "hides a tax ID typed into an ordinary field", :in_request do
      [ "Unit 900-55-1234", "EIN 98-7654321", "900551234" ].each { |name| create(:department, company: company, name: name) }
      expect(record!.metadata.to_json).to include("[number hidden]").and(satisfy { |json| !json.match?(/900-?55-?1234|98-7654321/) })
    end

    it "says a value changed when it reads the same once hidden, shortened or saved twice", :in_request do
      long = "x" * AuditChanges::TEXT_LIMIT
      employee.update_columns(zip: "96910-1234", city: "#{long} one")
      record!("spec#setup")
      employee.reload.update!(zip: "96910-5678")
      employee.update!(city: "#{long} two")
      expect(activity_changes("spec#saved", id: record!.id)).to contain_exactly("ZIP changed", "City changed")
      expect(AuditLog.pluck(:metadata).to_json).not_to match(/5678|1234/)

      employee.update!(zip: "96911")
      employee.update!(zip: "96910-9999")
      expect(activity_changes("spec#saved", id: record!.id)).to eq([ "ZIP changed" ])
    end

    it "counts calculated totals written straight to a paycheck, and names only its typed text", :in_request do
      period = create(:pay_period, company: company)
      items = create_list(:employee, 3, company: company, department: department).map { |person| create(:payroll_item, company: company, pay_period: period, employee: person) }
      record!("spec#setup")
      items.each { |item| item.update_columns(ytd_gross: 1000, ytd_net: 800, custom_columns_data: { "spec" => 1 }) }
      log = record!
      expect(log.metadata).to include("recalculated" => { "PayrollItem" => 3 })
      expect(log.metadata).not_to have_key("record_changes")

      items.first.update_columns(ytd_gross: 2000, check_memo: "Typed secret")
      expect(activity_changes("spec#saved", id: record!.id)).to eq([ "Check memo changed" ])
    end

    it "counts a new paycheck once when its totals were also written straight to it", :in_request do
      period = create(:pay_period, company: company)
      record!("spec#setup")
      people = create_list(:employee, AuditChanges::NEW_PAYCHECK_LIMIT + 2, company: company, department: department)
      items = people.map { |person| create(:payroll_item, company: company, pay_period: period, employee: person) }
      items.each { |item| item.update_columns(ytd_gross: 1000) }
      expect(record!.metadata["recalculated"]).to include("PayrollItem" => items.size)
    end

    it "keeps a record's place when only its second change is rolled back", :in_request do
      record!("spec#setup")
      departments = create_list(:department, AuditChanges::RECORD_LIMIT, company: company)
      Department.transaction(requires_new: true) do
        departments.first.update!(name: "Undone")
        raise ActiveRecord::Rollback
      end
      slots = Current.audit_changes.instance_variable_get(:@slots)[:other]
      expect(slots.size).to eq(AuditChanges::RECORD_LIMIT)
      expect(slots).to include([ "Department", departments.first.id ])
    end

    it "keeps room for what stayed when more than a list of records was rolled back", :in_request do
      record!("spec#setup")
      Department.transaction(requires_new: true) do
        (AuditChanges::RECORD_LIMIT + 5).times { |index| create(:department, company: company, name: "Undone #{index}") }
        raise ActiveRecord::Rollback
      end
      employee.update!(zip: "96916")
      log = record!
      expect(activity_changes("spec#saved", id: log.id)).to eq([ "ZIP: 96910 → 96916" ])
      expect(log.metadata).not_to have_key("record_changes_left_out")
    end

    it "keeps the pay period's own change in a first payroll run for 45 people" do
      people = create_list(:employee, 45, company: company, department: department, pay_rate: 15, hire_date: "2026-01-01")
      period = create(:pay_period, company: company, status: "draft", start_date: "2026-08-30", end_date: "2026-09-12", pay_date: "2026-09-18")
      config = AnnualTaxConfig.find_by(tax_year: 2026) || create(:annual_tax_config, tax_year: 2026)
      status = config.filing_status_configs.find_by(filing_status: "single") || create(:filing_status_config, annual_tax_config: config, filing_status: "single")
      create(:tax_bracket, filing_status_config: status, bracket_order: 1, min_income: 0, max_income: nil, rate: 0.10) if status.tax_brackets.none?
      TaxTable.find_or_create_by!(tax_year: 2026, filing_status: "single", pay_frequency: "biweekly") do |table|
        table.assign_attributes(ss_rate: 0.062, ss_wage_base: 184_500, medicare_rate: 0.0145, allowance_amount: 192.31,
          bracket_data: [ { min_income: 0, max_income: 999_999_999, rate: 0.10, base_tax: 0, threshold: 0 } ])
      end

      send_json(:post, "pay_periods/#{period.id}/run_payroll", employee_ids: people.map(&:id), hours: people.to_h { |person| [ person.id.to_s, { regular: 40, overtime: 0 } ] })
      expect(PayrollItem.where(pay_period: period).count).to eq(45)
      log = AuditLog.where("action like 'pay_periods%'").order(:id).last
      expect(activity_changes(log.action, id: log.id)).to include("Status: Draft → Calculated")
      expect(log.metadata["recalculated"]).to include("PayrollItem" => 45)
      expect(log.metadata).not_to have_key("record_changes_left_out")
    end

    it "counts new paychecks from a pay run instead of listing everyone", :in_request do
      period = create(:pay_period, company: company)
      people = create_list(:employee, 12, company: company, department: department)
      record!("spec#setup")
      people.each { |person| create(:payroll_item, company: company, pay_period: period, employee: person) }
      log = record!
      expect(log.metadata["recalculated"]).to include("PayrollItem" => 12)
      expect(collected(log).pluck("record_type")).not_to include("PayrollItem")
    end

    it "saves the person's change, and reports the failure without any values, when the entry can't be written" do
      reports = []
      allow(Rails.error).to receive(:report) { |error, **options| reports << [ error, options ] }
      allow(AuditLog).to receive(:record!).and_raise(ActiveRecord::StatementInvalid.new("PG error near 'Dededo'"))
      send_json(:patch, "employees/#{employee.id}", employee: { city: "Dededo" })

      expect(employee.reload.city).to eq("Dededo")
      report = reports.find { |_, options| options[:context].to_h[:action].to_s.include?("employees#update") }
      expect(report).to be_present
      expect(report.last[:context]).to include(request_id: be_present)
      expect(reports.map { |error, options| [ error.message, options ].to_s }.join).not_to include("Dededo")
    end

    it "saves the person's change when only the details can't be collected" do
      allow(AuditTrackedModels).to receive(:fields).and_raise("spec failure")
      send_json(:patch, "employees/#{employee.id}", employee: { city: "Dededo" })
      expect(employee.reload.city).to eq("Dededo")
      expect(entry("employees#update")).to be_present
    end

    it "starts each request empty, and leaves nothing behind for work after it" do
      send_json(:patch, "employees/#{employee.id}", employee: { city: "Dededo" })
      expect(Current.audit_changes).to be_nil
      send_json(:patch, "employees/#{employee.id}", employee: { city: "Tamuning" })
      expect(activity_changes("employees#update")).to include("City: Dededo → Tamuning")
      expect(entry("employees#update").metadata.to_json.scan("Dededo").size).to be <= 2
    end
  end

  describe "where an entry came from" do
    it "marks an entry written with no request behind it as an operator's" do
      log = AuditLog.record!(actor: AuditActor.operator("Release operator"), company_id: company.id, action: "spec#rake", record_type: "spec")
      expect(log).to have_attributes(ip_address: nil, request_id: nil)
      expect(AuditChangeList.new(log).written_from).to eq("Run by an operator, not from the app")
    end

    it "keeps the address of the click behind background work, and says who clicked" do
      stub_const("ActivityOriginSpecJob", Class.new(ApplicationJob) do
        self.rls_mode = :system
        def perform(company_id) = AuditLog.record!(company_id: company_id, action: "spec#job", record_type: "spec")
      end)
      job = Current.set(user: admin, actor: AuditActor.for_user(admin), request_id: "spec-click", ip_address: "192.0.2.9") { ActivityOriginSpecJob.new(company.id).serialize }
      ActiveJob::Base.execute(job)

      log = entry("spec#job")
      expect(log).to have_attributes(actor_type: "system_job", ip_address: "192.0.2.9", request_id: nil)
      expect(AuditChangeList.new(log, names: AuditChangeList.preload_names([ log ])).written_from).to eq("Background work started by Robin Sample")
      expect(log.metadata["started_by"]).to eq("type" => "staff_user", "id" => admin.id.to_s, "request_id" => "spec-click")
      expect(job.to_json).not_to include("Robin Sample")
    end

    it "says work nobody started was automatic, also in a job that names its own actor" do
      stub_const("ActivityScheduledSpecJob", Class.new(ApplicationJob) do
        self.rls_mode = :system
        def perform(company_id)
          Current.with_isolated_actor(AuditActor.system_job(self)) { AuditLog.record!(company_id: company_id, action: "spec#nightly", record_type: "spec") }
        end
      end)
      ActivityScheduledSpecJob.perform_now(company.id)
      expect(AuditChangeList.new(entry("spec#nightly")).written_from).to eq("Automatic")

      unmarked = AuditLog.record!(actor: AuditActor.system_job("Spec task"), company_id: company.id, action: "spec#task", record_type: "spec")
      expect(AuditChangeList.new(unmarked).written_from).to be_nil
    end

    it "keeps nothing about a tax client who started background work" do
      origin = { "request_id" => "spec-portal", "ip_address" => "192.0.2.44", "user_agent" => "Spec phone", "started_by" => { "type" => "tax_client", "id" => "77" } }
      log = Current.set(audit_origin: origin, background_job: true) { AuditLog.record!(actor: AuditActor.system_job("Spec"), company_id: company.id, action: "spec#portal", record_type: "spec") }
      expect(log.attributes.to_json).not_to match(/spec-portal|192\.0\.2\.44|Spec phone|tax_client/)
    end

    it "is caught by the suite when a request in another thread keeps no address", activity_without_ip: true do
      log = AuditLog.new(action: "spec#thread", actor_type: "staff_user")
      Thread.new do
        Thread.current[:activity_log_origin_guard_request] = true
        ActivityLogOriginGuard.watch(log)
      end.join
      expect(ActivityLogOriginGuard.missing).to eq([ "spec#thread (staff_user)" ])
    end

    it "fills the address in when code writes an entry directly", activity_without_ip: true do
      log = Current.set(request_id: "spec-direct", ip_address: "192.0.2.8", user_agent: "Spec") do
        AuditLog.create!(user: admin, company: company, action: "spec#direct", record_type: "spec")
      end
      expect(log).to have_attributes(ip_address: "192.0.2.8", request_id: "spec-direct", user_agent: "Spec")
    end
  end

  describe "who can read them" do
    let!(:log) do
      create(:audit_log, user: admin, company: company, organization: organization, action: "employees#update", record_type: "employees", record_id: employee.id,
        ip_address: "192.0.2.7", metadata: { record_changes: [ { record_type: "Employee", record_id: employee.id, name: "Ada Example", event: "updated",
          before_values: { pay_rate: "15.0" }, after_values: { pay_rate: "16.0" } } ] })
    end

    it "gives the log screen the lines and the address, and the file its before and after columns" do
      get "/api/v1/admin/audit_logs", headers: headers
      row = response.parsed_body["data"].find { |data| data["id"] == log.id }
      expect(row["ip_address"]).to eq("192.0.2.7")
      expect(row.dig("changes", "groups")).to eq([ { "record" => "Employee Ada Example", "event" => "Changed",
        "changes" => [ { "label" => "Pay rate", "before" => "$15.00", "after" => "$16.00", "hidden" => false } ] } ])
      expect(row["metadata"]).not_to have_key("record_changes")

      get "/api/v1/admin/audit_logs/export", headers: headers
      line = CSV.parse(response.body, headers: true).find { |data| data["Record ID"] == employee.id.to_s }
      expect(line.to_h).to include("Before" => "Employee Ada Example – Pay rate: $15.00", "After" => "Employee Ada Example – Pay rate: $16.00", "IP address" => "192.0.2.7")
    end

    it "never lets a cell run as a formula, whatever comes before the sign" do
      [ " =1+1", "\t+1", "\n-1", "\u00a0@now" ].each_with_index do |typed, index|
        create(:audit_log, user: admin, company: company, organization: organization, action: "spec#formula", record_type: "spec", record_id: index + 1,
          metadata: { before_values: { "#{typed} was" => "a" }, after_values: { "#{typed} is" => "b" } })
      end
      # A label read from a name people typed: the only text that can start a cell.
      allow_any_instance_of(AuditChangeList).to receive(:label) { |_, field| field }
      get "/api/v1/admin/audit_logs/export", headers: headers
      rows = CSV.parse(response.body, headers: true).select { |row| row["Technical action"] == "spec#formula" }
      expect(rows.size).to eq(4)
      expect(rows.flat_map { |row| [ row["Before"], row["After"] ] }).to all(start_with("'"))
    end

    it "shows an entry's own typed notes only as changed, on the screen and in the file" do
      older = create(:audit_log, user: admin, company: company, organization: organization, action: "spec#older_notes", record_type: "spec",
        metadata: { changed_fields: %w[notes], before_values: { notes: "Typed first secret" }, after_values: { notes: "Typed second secret" } })
      expect(older.reload.metadata.to_json).to include("Typed first secret")

      get "/api/v1/admin/audit_logs", headers: headers
      row = response.parsed_body["data"].find { |data| data["id"] == older.id }
      expect(row.dig("changes", "groups", 0, "changes")).to eq([ { "label" => "Notes", "before" => nil, "after" => nil, "hidden" => true } ])
      expect(response.body).not_to include("Typed")
      get "/api/v1/admin/audit_logs/export", headers: headers
      expect(response.body).to include("Notes: changed, not shown").and(satisfy { |text| text.exclude?("Typed") })
    end

    it "leaves them out of a record's own activity for people who can't open the log" do
      allow(StaffRolePolicy).to receive(:allowed?).and_wrap_original { |original, user, capability, **options| capability == :view_audit_history ? false : original.call(user, capability, **options) }
      get "/api/v1/admin/record_activities/employees/#{employee.id}", headers: headers
      row = response.parsed_body["data"].find { |data| data["id"] == log.id }
      expect(row.keys).not_to include("changes", "written_from", "ip_address")
      # Without its time, which can hold "16.0" too (20:14:16.068).
      expect(row.except("created_at").to_json).not_to include("16.0", "192.0.2.7")
    end

    it "shows nothing to another firm, another client's staff or a client's own login" do
      [ create(:user, role: :admin, company: create(:company)), create(:user, organization: organization, company: create(:company, organization: organization), role: :accountant),
        create(:user, :with_client_assignment, company: company, role: "client") ].each do |person|
        allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(person)
        get "/api/v1/admin/audit_logs", headers: headers
        expect(response.body).not_to include("192.0.2.7", "Ada Example")
      end
    end
  end
end
