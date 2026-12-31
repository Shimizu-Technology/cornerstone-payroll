# frozen_string_literal: true

require "rails_helper"

# "Last paid" and "Not paid in 60 days" on the firm's employee list and the
# client portal's. It is 6 a.m. on Jan 10, 2027 in Guam and still Jan 9 in
# UTC, so a rule read on the UTC date fails the 60-day edges below:
# Nov 11, 2026 is day 60 and Nov 10 is day 61.
RSpec.describe "Employee last paid", type: :request, frozen_at: Time.utc(2027, 1, 9, 20) do
  include EmployeeLinkHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Harbor Finch Kitchen") }
  let(:department) { create(:department, company: company) }
  let(:staff) { login(role: "admin", clerk_id: "user_last_paid_staff") }
  let(:manager) { login(role: "client", clerk_id: "user_last_paid_manager") }
  let(:viewer) { login(role: "client", client_access_level: "viewer", clerk_id: "user_last_paid_viewer") }
  let(:day_60) { Date.new(2026, 11, 11) }
  let(:day_61) { Date.new(2026, 11, 10) }

  def login(**attributes)
    create(:user, company: company, organization: organization, **attributes).tap do |user|
      CompanyAssignment.find_or_create_by!(user: user, company: company)
    end
  end

  def headers(user, for_company = company)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => for_company.id.to_s)
  end

  def person(first_name, for_company: company, **attributes)
    create(:employee, company: for_company, department: (department if for_company == company), first_name: first_name, last_name: "Example",
      hire_date: Date.new(2025, 1, 6), **attributes)
  end

  def payday(date, trait = :committed, for_company: company, **attributes)
    create(:pay_period, *(trait unless trait == :draft), company: for_company, start_date: date - 18, end_date: date - 5, pay_date: date, **attributes)
  end

  def pay(employee, date, trait = :committed, period: nil, **attributes)
    period ||= payday(date, trait, for_company: employee.company)
    create(:payroll_item, employee: employee, company: employee.company, pay_period: period, gross_pay: 500, net_pay: 400, **attributes)
  end

  def fetch(user, path, **params)
    get path, headers: headers(user), params: params
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def dates(body) = body.fetch("data").to_h { |row| [ row.fetch("first_name"), row.fetch("last_paid_on") ] }
  def names(body) = body.fetch("data").map { |row| row.fetch("first_name") }

  { "the firm's list" => [ :staff, "/api/v1/admin/employees" ], "the client portal's list" => [ :manager, "/api/v1/client/employees" ] }.each do |label, (login_name, path)|
    describe label do
      let(:reader) { public_send(login_name) }

      it "shows the latest pay date that counts, a future one included, and nil for never paid" do
        ana = person("Ana")
        [ Date.new(2026, 12, 18), Date.new(2026, 12, 31), Date.new(2026, 12, 4) ].each { |date| pay(ana, date) }
        pay(person("Ben"), Date.new(2027, 1, 15))
        person("Cy")

        expect(dates(fetch(reader, path, include_last_paid: true))).to eq("Ana" => "2026-12-31", "Ben" => "2027-01-15", "Cy" => nil)
      end

      it "leaves out drafts, zero pay, voided payrolls, reversed paychecks and rows marked as never pay" do
        good = Date.new(2026, 12, 4)
        later = Date.new(2026, 12, 31)
        people = %w[Draft Approved Zero Voided Reversed Disposed].index_with { |name| person(name).tap { |employee| pay(employee, good) } }
        pay(people["Draft"], later, :draft)
        pay(people["Approved"], later, :approved)
        pay(people["Zero"], later, gross_pay: 0, net_pay: 0)
        pay(people["Voided"], later, :voided)
        pay(people["Reversed"], later).update_columns(payroll_reversed_at: Time.current,
          payroll_reversed_by_id: staff.id, payroll_reversal_reason: "Paid in error")
        empty = pay(people["Disposed"], later, gross_pay: 0, net_pay: 0, hours_worked: 0)
        PayrollItemLegacyDisposition.create!(payroll_item: empty, company: company, created_by: staff,
          reason: PayrollItemLegacyDisposition::REASON, evidence_digest: "a" * 64)

        expect(dates(fetch(reader, path, include_last_paid: true)).values.uniq).to eq([ good.iso8601 ])
      end

      it "leaves out a correction that takes pay back, and counts a paycheck its deductions used up" do
        pay(person("Back"), Date.new(2026, 10, 9)).tap do |first|
          # More gross but more withholding: the correction pays nothing out.
          pay(first.employee, Date.new(2026, 12, 18)).update_columns(gross_pay: 10, net_pay: -40)
        end
        pay(person("Garnished"), Date.new(2026, 12, 18)).update_columns(net_pay: 0)

        body = fetch(reader, path, include_last_paid: true)
        expect(dates(body)).to eq("Back" => "2026-10-09", "Garnished" => "2026-12-18")
        expect(body.dig("meta", "not_paid_recently_count")).to eq(1)
      end

      it "counts a payroll that replaced a voided one, and pay whose paper check was voided to be written again" do
        redone = person("Redone")
        original = payday(Date.new(2026, 12, 31), :voided)
        pay(redone, nil, period: original)
        pay(redone, nil, period: payday(Date.new(2026, 12, 30), correction_status: "correction", source_pay_period: original))
        pay(person("Reissue"), Date.new(2026, 12, 31), voided: true, voided_at: Time.current, void_reason: "Lost in the mail, reissue")

        expect(dates(fetch(reader, path, include_last_paid: true))).to eq("Redone" => "2026-12-30", "Reissue" => "2026-12-31")
      end

      it "counts paychecks imported from an earlier provider, but not unlocked, voided or year-to-date rows" do
        import = ->(name, **attributes) do
          create(:historical_paycheck, employee: person(name), pay_date: Date.new(2026, 12, 31),
            period_start: Date.new(2026, 12, 14), period_end: Date.new(2026, 12, 27), **attributes)
        end
        import.call("Imported")
        import.call("Preview", batch_status: "previewed")
        import.call("Totals", period_type: "opening_summary", reconciliation_status: "opening_summary")
        voided = import.call("Undone")
        HistoricalPaycheckAdjustment.new(company: company, historical_paycheck: voided, created_by: staff, kind: "void",
          effective_pay_date: voided.pay_date, filing_year: 2026, filing_quarter: 4, reason: "Never cashed", idempotency_key: "undone",
          gross_pay: -1_000, adjusted_gross: -1_000, net_pay: -900).save!(validate: false)

        expect(dates(fetch(reader, path, include_last_paid: true)))
          .to eq("Imported" => "2026-12-31", "Preview" => nil, "Totals" => nil, "Undone" => nil)
      end

      it "lists people on day 61 and not on day 60, with the same count, whatever status the page was on" do
        pay(person("Sixty"), day_60)
        pay(person("SixtyOne"), day_61)
        person("NewHire", hire_date: day_60)
        person("NeverPaid", hire_date: day_61)
        pay(person("Recent", hire_date: day_61), Date.new(2026, 12, 31))
        pay(person("Upcoming"), Date.new(2027, 1, 15))

        body = fetch(reader, path, not_paid_recently: true)
        expect(names(body)).to contain_exactly("SixtyOne", "NeverPaid")
        expect(body.fetch("meta")).to include("total_count" => 2, "not_paid_recently_count" => 2)
        %w[active terminated].each do |status|
          expect(fetch(reader, path, include_last_paid: true, status: status).dig("meta", "not_paid_recently_count")).to eq(2)
        end
        expect(names(fetch(reader, path, not_paid_recently: true, status: "terminated"))).to contain_exactly("SixtyOne", "NeverPaid")
      end

      it "turns the day at midnight in Guam" do
        pay(person("Edge"), day_60)
        travel_to(Time.utc(2027, 1, 10, 13, 59, 59))
        expect(names(fetch(reader, path, not_paid_recently: true))).to eq([])
        travel_to(Time.utc(2027, 1, 10, 14))
        expect(names(fetch(reader, path, not_paid_recently: true))).to eq([ "Edge" ])
      end

      it "goes by the day the record was added, in Guam, when there is no hire date" do
        # 13:59 UTC is still that day in Guam; 14:00 UTC is the next.
        old = person("OldRecord")
        new = person("NewRecord")
        old.update_columns(hire_date: nil, created_at: Time.utc(2026, 11, 10, 13, 59))
        new.update_columns(hire_date: nil, created_at: Time.utc(2026, 11, 10, 14))

        expect(names(fetch(reader, path, not_paid_recently: true))).to eq([ "OldRecord" ])
      end

      it "leaves out people already ended or inactive, and contractors still on their W-9" do
        person("Here")
        person("Ended").update_columns(status: "terminated", termination_date: Date.new(2026, 9, 1))
        person("Paused").update_columns(status: "inactive")
        person("Intake", employment_type: "contractor", contractor_type: "individual", contractor_pay_type: "flat_fee")
          .update_columns(status: "inactive", w9_intake_pending: true, pay_rate: 0)

        expect(names(fetch(reader, path, not_paid_recently: true, w9_intake: "include"))).to eq([ "Here" ])
      end

      it "keeps the page's other filters in both the list and the count" do
        person("Noel")
        person("Wren")

        body = fetch(reader, path, not_paid_recently: true, search: "wre")
        expect(names(body)).to eq([ "Wren" ])
        expect(body.dig("meta", "not_paid_recently_count")).to eq(1)
      end

      it "sorts by last paid, never paid first, and last when reversed" do
        pay(person("Later"), Date.new(2026, 12, 31))
        pay(person("Sooner"), Date.new(2026, 12, 4))
        person("Never")

        expect(names(fetch(reader, path, include_last_paid: true, sort_by: "last_paid", sort_direction: "asc"))).to eq(%w[Never Sooner Later])
        expect(names(fetch(reader, path, include_last_paid: true, sort_by: "last_paid", sort_direction: "desc"))).to eq(%w[Later Sooner Never])
        expect(names(fetch(reader, path, not_paid_recently: true, sort_by: "last_paid"))).to eq(%w[Never])
      end

      it "adds two queries to the page however many people it lists, and none when nobody asked" do
        read = ->(**params) do
          queries = []
          listener = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/\A\s*(SELECT|WITH)/i) && !payload[:cached] && payload[:name] != "SCHEMA" }
          ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { fetch(reader, path, **params) }
          queries
        end
        2.times { |n| pay(person("First#{n}"), Date.new(2026, 12, 4) + n) }
        read.call(include_last_paid: true) # anything Rails loads once
        few = read.call(include_last_paid: true)
        plain = read.call
        6.times { |n| pay(person("More#{n}"), Date.new(2026, 12, 10) + n) }
        many = read.call(include_last_paid: true)

        expect(few.grep(/AS paid_on/).size).to eq(2)
        expect(many.grep(/AS paid_on/).size).to eq(2)
        expect(few.size - plain.size).to eq(2)
        expect(many.size - read.call.size).to eq(2)
        expect(plain.grep(/AS paid_on/)).to eq([])
      end

      it "stays out of lists that don't ask and out of contact details, and shows on the person's page" do
        ana = person("Ana")
        pay(ana, Date.new(2026, 12, 31))

        plain = fetch(reader, path)
        expect(plain.fetch("data").sole).not_to have_key("last_paid_on")
        expect(plain.fetch("meta")).not_to have_key("not_paid_recently_count")
        contact = fetch(reader, path, view: "contact", include_last_paid: true)
        expect(contact.fetch("data").sole).not_to have_key("last_paid_on")
        expect(contact.fetch("meta")).not_to have_key("not_paid_recently_count")
        expect(fetch(reader, "#{path}/#{ana.id}").dig("data", "last_paid_on")).to eq("2026-12-31")
        expect(fetch(reader, "#{path}/#{person('Cy').id}").fetch("data")).to include("last_paid_on" => nil)
      end

      it "never counts or lists another company's people or pay" do
        other = create(:company, organization: organization, name: "Reef Lantern Shop")
        pay(person("Elsewhere", for_company: other), day_61)
        pay(person("Mine"), day_61)

        body = fetch(reader, path, not_paid_recently: true)
        expect(names(body)).to eq([ "Mine" ])
        expect(body.dig("meta", "not_paid_recently_count")).to eq(1)

        get path, headers: headers(reader, other), params: { not_paid_recently: true }
        expect(response).to have_http_status(login_name == :staff ? :ok : :forbidden)
      end

      it "refuses a login from another firm, and an employee's login" do
        outside = create(:company, organization: create(:organization), name: "Outside Co")
        outsider = create(:user, company: outside, organization: outside.organization, role: login_name == :staff ? "admin" : "client", clerk_id: "user_last_paid_outside")
        CompanyAssignment.find_or_create_by!(user: outsider, company: outside)
        worker = create(:user, company: company, organization: organization, role: "portal_employee", clerk_id: "user_last_paid_worker")
        pay(person("Mine"), day_61)

        [ outsider, worker ].each do |user|
          get path, headers: headers(user), params: { not_paid_recently: true }
          expect(response).to have_http_status(:forbidden)
          expect(response.body).not_to include("Mine", "last_paid_on", "not_paid_recently_count")
        end
      end
    end
  end

  it "lets a view-only client look at the dates, the filter and the person" do
    ana = person("Ana")
    pay(ana, day_61)

    body = fetch(viewer, "/api/v1/client/employees", not_paid_recently: true)
    expect(dates(body)).to eq("Ana" => day_61.iso8601)
    expect(body.dig("meta", "not_paid_recently_count")).to eq(1)
    expect(fetch(viewer, "/api/v1/client/employees/#{ana.id}").dig("data", "last_paid_on")).to eq(day_61.iso8601)
  end

  it "gives a staff member limited to one client only that client's people" do
    other = create(:company, organization: organization, name: "Reef Lantern Shop")
    limited = login(role: "accountant", clerk_id: "user_last_paid_limited")
    pay(person("Mine"), day_61)
    pay(person("Elsewhere", for_company: other), day_61)

    expect(names(fetch(limited, "/api/v1/admin/employees", not_paid_recently: true))).to eq([ "Mine" ])
    get "/api/v1/admin/employees", headers: headers(limited, other), params: { not_paid_recently: true }
    expect(response).to have_http_status(:forbidden)
  end

  it "reads a practice copy's copied payrolls as pay, as its pay history does" do
    ana = person("Ana")
    source = payday(Date.new(2026, 12, 31), for_company: create(:company, organization: organization))
    pay(ana, Date.new(2026, 12, 31), :approved).pay_period
      .update_columns(test_workspace_role: "baseline", test_workspace_source_pay_period_id: source.id)

    expect(EmployeeLastPaid.on(ana)).to eq(Date.new(2026, 12, 31))
  end
end
