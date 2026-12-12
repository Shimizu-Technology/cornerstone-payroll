# frozen_string_literal: true

require "rails_helper"

# p4.05 (#997): the profitability report and link queue read the native Tax
# IDs p4.04 backfilled once the organization's Tax Practice timekeeping master
# is on, and nothing changes while it is off.
RSpec.describe "Client profitability native reader switchover" do
  let(:practice) { create(:company, name: "Sample Practice") }
  let(:organization) { practice.organization }
  let(:acme) { create(:company, organization: organization, name: "Acme Bakery") }
  let(:beta) { create(:company, organization: organization, name: "Beta Builders") }
  let(:admin) { create(:user, organization: organization, company: practice, role: :org_admin) }
  let(:avery) { create(:employee, company: practice, first_name: "Avery", last_name: "Sample") }
  let(:blake) { create(:employee, company: practice, first_name: "Blake", last_name: "Sample") }
  # Left the firm before the cutover: the crosswalk never bound their Tax
  # login, so every row and link of theirs keeps native_user_id nil.
  let(:pat) { create(:employee, company: practice, first_name: "Pat", last_name: "Former", status: "terminated") }
  let(:settings) do
    ClientProfitabilitySetting.create!(organization: organization, practice_company: practice, tax_prep_service_names: [ "Tax Preparation" ])
  end
  let(:import) do
    WorkHourImport.create!(organization: organization, range_start: Date.new(2026, 10, 1), range_end: Date.new(2026, 10, 31),
                           status: "succeeded", finished_at: Time.current)
  end
  let(:period) { ClientProfitability::Period.parse("2026-10", "2026-10") }

  def paycheck(employee, gross:)
    pay_date = Date.new(2026, 10, 15)
    pay_period = PayPeriod.find_by(company: practice, pay_date: pay_date) ||
      create(:pay_period, :committed, company: practice, start_date: pay_date - 14, end_date: pay_date - 5, pay_date: pay_date)
    create(:payroll_item, company: practice, employee: employee, pay_period: pay_period, gross_pay: gross,
           employer_social_security_tax: 0, employer_medicare_tax: 0)
  end

  def hours(tax_user_id, hours, client_id: nil, client_name: nil, category: "Bookkeeping", category_id: nil, task: nil, task_id: nil)
    WorkHourRow.create!(organization: organization, work_hour_import: import, tax_user_id: tax_user_id, email: "user#{tax_user_id}@example.test",
                        work_date: Date.new(2026, 10, 12), tax_client_id: client_id, client_name: client_name || (client_id ? "Tax client #{client_id}" : "Unassigned"),
                        unassigned: client_id.nil?, category: category, category_id: category_id, task: task, task_id: task_id, hours: hours,
                        approval_state: "approved")
  end

  # What TaxMigration::PayrollCrosswalkBackfill records: native IDs beside
  # the legacy ones, which never change.
  def backfill!(clients: {}, users: {}, categories: {})
    clients.each do |legacy, native|
      WorkHourRow.where(organization_id: organization.id, tax_client_id: legacy).update_all(native_tax_client_id: native)
      WorkHourClientLink.where(organization_id: organization.id, tax_client_id: legacy).update_all(native_tax_client_id: native)
    end
    users.each do |legacy, native|
      WorkHourRow.where(organization_id: organization.id, tax_user_id: legacy).update_all(native_user_id: native)
      WorkHourStaffLink.where(organization_id: organization.id, tax_user_id: legacy).update_all(native_user_id: native)
    end
    categories.each do |legacy, native|
      WorkHourRow.where(organization_id: organization.id, category_id: legacy).update_all(native_category_id: native)
    end
  end

  def report
    TenantScope.as_system(reason: "Profitability spec") do
      ClientProfitability::Report.new(organization: organization, settings: settings.reload, period: period).call
    end
  end

  def link_queue
    TenantScope.as_system(reason: "Profitability spec") do
      ClientProfitability::LinkQueue.new(organization: organization, settings: settings.reload).call
    end
  end

  # The report without the fields only a switched-over report adds.
  def comparable(result)
    strip = ->(line) { line.except(:native_tax_client_id, :key) }
    result.merge(clients: result[:clients].map(&strip), unassigned: result[:unassigned].map(&strip))
  end

  def line(result, name)
    (result[:clients] + result[:unassigned]).find { |entry| entry[:name] == name }
  end

  before do
    FinanceBook.default_for!(organization)
    settings
    paycheck(avery, gross: 3000)
    paycheck(blake, gross: 2000)
    paycheck(pat, gross: 1500)

    WorkHourClientLink.create!(organization: organization, tax_client_id: 345, disposition: "company", company: acme)
    WorkHourClientLink.create!(organization: organization, tax_client_id: 346, disposition: "company", company: beta)
    WorkHourStaffLink.create!(organization: organization, tax_user_id: 12, disposition: "employee", employee: avery)
    WorkHourStaffLink.create!(organization: organization, tax_user_id: 13, disposition: "employee", employee: blake)
    WorkHourStaffLink.create!(organization: organization, tax_user_id: 16, disposition: "employee", employee: pat)

    hours(12, 6, client_id: 345, category_id: 40)
    hours(12, 2, client_id: 346)
    hours(13, 4, client_id: 346)
    hours(13, 3, client_id: 999, client_name: "Gamma LLC")
    hours(16, 5, client_id: 345, category_id: 40) # Pat, terminated
    hours(16, 1, client_id: 346)
    hours(14, 3, client_id: 345) # not linked
  end

  # Legacy client 345 became native 346 and 346 became 345: equal numbers
  # that name different clients in the two ID spaces.
  let(:swapped_crosswalk) { { clients: { 345 => 346, 346 => 345, 999 => 7001 }, users: { 12 => 900, 13 => 901 }, categories: { 40 => 50 } } }

  it "ignores native IDs entirely while the switch is off" do
    before_backfill = report
    queue_before = link_queue
    backfill!(**swapped_crosswalk)

    expect(TaxPracticeNativeMaster.enabled?(organization)).to be(false)
    expect(report).to eq(before_backfill)
    expect(link_queue).to eq(queue_before)
    expect(report[:clients].first).not_to have_key(:native_tax_client_id)
  end

  it "keeps every total, line and person identical after switchover, terminated staff included" do
    backfill!(**swapped_crosswalk)
    before_switch = report
    native_clock_master_on!(organization)
    after_switch = report

    expect(comparable(after_switch)).to eq(comparable(before_switch))
    expect(after_switch[:totals]).to eq(before_switch[:totals])
    expect(after_switch[:staff]).to eq(before_switch[:staff])
    expect(after_switch[:unallocated_costs]).to eq(before_switch[:unallocated_costs])

    # Swapped IDs never cross: Acme still has its own hours.
    acme_line = line(after_switch, "Acme Bakery")
    expect(acme_line).to include(hours: "14.00", native_tax_client_id: nil)
    expect(acme_line[:people].map { |person| person.slice(:name, :hours, :cost) }).to include(
      { name: "Avery Sample", hours: "6.00", cost: before_switch_cost(before_switch, "Acme Bakery", "Avery Sample") },
      { name: "Pat Former", hours: "5.00", cost: before_switch_cost(before_switch, "Acme Bakery", "Pat Former") }
    )
    expect(line(after_switch, "Beta Builders")[:hours]).to eq("7.00")
    gamma = line(after_switch, "Gamma LLC")
    expect(gamma).to include(key: "native_tax_client:7001", tax_client_id: 999, native_tax_client_id: 7001)
  end

  it "keeps a terminated person's historical hours, cost and attribution exactly as before" do
    terminated = lambda do |result|
      %w[Acme\ Bakery Beta\ Builders].to_h do |name|
        person = line(result, name)[:people].find { |entry| entry[:tax_user_id] == 16 }
        [ name, person.slice(:hours, :cost, :linked, :categories) ]
      end.merge(staff: result[:staff].find { |entry| entry[:tax_user_ids] == [ 16 ] })
    end
    backfill!(**swapped_crosswalk)
    before_switch = terminated.call(report)
    native_clock_master_on!(organization)

    expect(terminated.call(report)).to eq(before_switch)
    expect(before_switch[:staff]).to include(name: "Pat Former", status: "employee", hours: "6.00", cost: "1500.00")
    expect(WorkHourStaffLink.find_by(tax_user_id: 16).native_user_id).to be_nil
  end

  it "never counts hours under a legacy link that belongs to a different native client" do
    backfill!(clients: { 345 => 346 })
    # The link was recorded for another native client than its rows were.
    WorkHourClientLink.where(tax_client_id: 345).update_all(native_tax_client_id: 8000)
    native_clock_master_on!(organization)

    result = report
    expect(line(result, "Acme Bakery")).to be_nil
    expect(result[:unassigned].find { |entry| entry[:native_tax_client_id] == 346 }).to include(kind: "unlinked_client", tax_client_id: 345,
                                                                                                hours: "14.00")
  end

  it "matches rows by legacy ID to a link with no native ID, and rows with no native ID as before" do
    backfill!(clients: { 345 => 346 })
    WorkHourClientLink.where(tax_client_id: 345).update_all(native_tax_client_id: nil)
    native_clock_master_on!(organization)

    result = report
    expect(line(result, "Acme Bakery")[:hours]).to eq("14.00")
    expect(line(result, "Beta Builders")[:hours]).to eq("7.00")
  end

  it "counts a second Tax login of a linked person as that person once switched over" do
    backfill!(users: { 12 => 900 })
    hours(20, 2, client_id: 345)
    WorkHourRow.where(tax_user_id: 20).update_all(native_user_id: 900)
    off = report
    expect(line(off, "Acme Bakery")[:people].map { |person| [ person[:name], person[:hours] ] }).to include([ "user20@example.test", "2.00" ])

    native_clock_master_on!(organization)
    on = report
    acme_people = line(on, "Acme Bakery")[:people].to_h { |person| [ person[:name], person[:hours] ] }
    expect(acme_people).to include("Avery Sample" => "8.00")
    expect(acme_people).not_to have_key("user20@example.test")
    expect(on[:totals][:hours]).to eq(off[:totals][:hours])
    # Mark's pay is spread over his hours from both logins.
    expect(on[:staff].find { |entry| entry[:name] == "Avery Sample" }).to include(hours: "10.00", cost: "3000.00")
  end

  it "uses the native service names for category details once switched over" do
    backfill!(categories: { 40 => 50 })
    TenantScope.with_company(practice.id) do
      TimekeepingPracticeChoice.create!(company: practice, source_instance: TaxPracticeNativeMaster::CHOICE_SOURCE, kind: "category",
                                        source_id: 50, name: "Monthly bookkeeping", first_seen_revision: "native-1",
                                        last_seen_revision: "native-1", last_synced_at: Time.current)
    end
    expect(line(report, "Acme Bakery")[:people].flat_map { |person| person[:categories].pluck(:category) }.uniq).to eq([ "Bookkeeping" ])

    native_clock_master_on!(organization)
    categories = line(report, "Acme Bakery")[:people].flat_map { |person| person[:categories].pluck(:category) }.uniq
    expect(categories).to contain_exactly("Monthly bookkeeping", "Bookkeeping")
  end

  it "never counts a Tax Practice (§7216) invoice customer, whichever ID the link is found by" do
    book = FinanceBook.default_for!(organization)
    recipient = TenantScope.with_tax_staff(organization.id) do
      InvoiceRecipient.create!(organization_id: organization.id, finance_book: book, tax_practice_origin: true, name: "Filer, Guarded",
                               email: "guarded@example.test")
    end
    link = WorkHourClientLink.new(organization: organization, tax_client_id: 777, disposition: "recipient", invoice_recipient: recipient)
    link.save!(validate: false)
    hours(13, 2, client_id: 777, client_name: "Filer, Guarded")
    backfill!(clients: { 777 => 7770 })
    native_clock_master_on!(organization)

    result = report
    expect(result[:clients].map { |entry| entry[:invoice_recipient_id] }).not_to include(recipient.id)
    expect(result[:unassigned].find { |entry| entry[:native_tax_client_id] == 7770 }).to include(kind: "unlinked_client", hours: "2.00")
    queued = link_queue
    expect(queued[:clients].find { |client| client[:tax_client_id] == 777 }).to include(link: nil, native_tax_client_id: 7770)
    expect(queued[:recipients].pluck(:id)).not_to include(recipient.id)
  end

  it "matches the link queue the way the report does once switched over" do
    backfill!(**swapped_crosswalk)
    WorkHourClientLink.where(tax_client_id: 346).update_all(native_tax_client_id: 8000) # recorded for another native client
    hours(20, 2, client_id: 345)
    WorkHourRow.where(tax_user_id: 20).update_all(native_user_id: 900)
    off = link_queue
    expect(off[:clients].first).not_to have_key(:native_tax_client_id)
    expect(off[:staff].find { |person| person[:tax_user_id] == 20 }[:link]).to be_nil

    native_clock_master_on!(organization)
    queued = link_queue
    clients = queued[:clients].index_by { |client| client[:tax_client_id] }
    expect(clients[345]).to include(native_tax_client_id: 346)
    expect(clients[345][:link]).to include(disposition: "company", company_id: acme.id)
    expect(clients[346]).to include(native_tax_client_id: 345, link: nil)
    staff = queued[:staff].index_by { |person| person[:tax_user_id] }
    expect(staff[20]).to include(native_user_id: 900)
    expect(staff[20][:link]).to include(employee_id: avery.id)
    expect(staff[16]).to include(native_user_id: nil)
    expect(staff[16][:link]).to include(employee_id: pat.id)
  end

  def before_switch_cost(result, client_name, person_name)
    line(result, client_name)[:people].find { |person| person[:name] == person_name }[:cost]
  end
end
