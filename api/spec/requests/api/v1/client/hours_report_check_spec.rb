# frozen_string_literal: true

require "rails_helper"

# Before a client sends, the portal reads the dates printed in the hours
# report and warns when they aren't this payday's. Nothing is saved.
RSpec.describe "Client hours report check", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:org) { create(:organization) }
  let(:company) { create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:other_company) { create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:client) { create(:user, company: company, organization: org, role: "client") }
  let(:viewer) { create(:user, company: company, organization: org, role: "client", client_access_level: "viewer") }
  let(:staff) { create(:user, company: company, organization: org, role: "accountant") }
  let(:ref) { "2026-11-02_2026-11-15" }
  let(:path) { "/api/v1/client/payroll_submission_periods/#{ref}/check_hours_report" }
  let(:rows) { [ { name: "Example, Avery", regular_hours: 40, regular_pay: 600 } ] }

  before do
    travel_to Time.zone.parse("2026-11-17 02:00:00 UTC")
    manual_biweekly_schedule!(company)
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20))
    [ client, viewer, staff ].each { |user| CompanyAssignment.create!(user: user, company: company) }
  end

  after { travel_back }

  def act_as(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  def report(name, start_date, end_date)
    Rack::Test::UploadedFile.new(build_revel_pdf(rows, period_start: start_date, period_end: end_date), "application/pdf", true, original_filename: name)
  end

  def check(file, target = company)
    post path, params: { revel_payroll: file }, headers: { "X-Company-Id" => target.id.to_s }
  end

  it "says the report matches this payday" do
    act_as(client)
    check(report("hours.pdf", Date.new(2026, 11, 2), Date.new(2026, 11, 15)))

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data")).to eq("start_date" => "2026-11-02", "end_date" => "2026-11-15", "matches" => true)
  end

  it "reads the dates inside a renamed file, not its name, and saves nothing" do
    act_as(client)
    file = report("payroll_2026-11-02_00-00_to_2026-11-15_23-59.pdf", Date.new(2026, 10, 19), Date.new(2026, 11, 1))

    expect { check(file) }.not_to change { [ ClientDocument.count, PayrollSubmission.count, PayrollSubmissionPeriod.count, AuditLog.count ] }
    expect(response.parsed_body.fetch("data")).to eq("start_date" => "2026-10-19", "end_date" => "2026-11-01", "matches" => false)
  end

  it "says nothing about a file it can't read" do
    act_as(client)
    check(synthetic_pdf)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data")).to eq("start_date" => nil, "end_date" => nil, "matches" => nil)
  end

  it "says nothing, without an error, about a broken or locked PDF" do
    act_as(client)
    body = +"%PDF-1.7\n"
    offsets = [ "<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [] /Count 0 >>",
      "<< /Filter /Standard /V 4 /R 4 /CF 123 /StmF /StdCF /StrF /StdCF >>" ].each_with_index.map do |object, index|
      body.bytesize.tap { body << "#{index + 1} 0 obj\n#{object}\nendobj\n" }
    end
    xref = body.bytesize
    body << "xref\n0 4\n0000000000 65535 f \n" << offsets.map { |offset| format("%010d 00000 n \n", offset) }.join
    body << "trailer\n<< /Size 4 /Root 1 0 R /Encrypt 3 0 R /ID [<00><00>] >>\nstartxref\n#{xref}\n%%EOF\n"
    locked = Tempfile.new([ "locked", ".pdf" ]).tap { |tmp| tmp.write(body); tmp.close }
    expect { PDF::Reader.new(locked.path) }.to raise_error(NoMethodError)
    check(Rack::Test::UploadedFile.new(locked.path, "application/pdf", true, original_filename: "hours.pdf"))

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data")).to eq("start_date" => nil, "end_date" => nil, "matches" => nil)
  end

  it "trusts only the dates on a Revel payroll report's first pages" do
    act_as(client)
    other = Tempfile.new([ "invoice", ".pdf" ]).tap(&:close)
    Prawn::Document.generate(other.path) { |pdf| pdf.text("Invoice for services 2026-10-19 to 2026-11-01") }
    check(Rack::Test::UploadedFile.new(other.path, "application/pdf", true, original_filename: "payroll_2026-10-19_to_2026-11-01.pdf"))

    expect(response.parsed_body.fetch("data")).to eq("start_date" => nil, "end_date" => nil, "matches" => nil)
  end

  it "ignores a file named .pdf that isn't one" do
    act_as(client)
    fake = Tempfile.new([ "fake", ".pdf" ]).tap { |tmp| tmp.write("From 10/19/2026 To 11/01/2026 #{RevelPdfFixtureHelper::REVEL_HEADER}"); tmp.close }
    check(Rack::Test::UploadedFile.new(fake.path, "application/pdf", true, original_filename: "hours.pdf"))

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("data")).to eq("start_date" => nil, "end_date" => nil, "matches" => nil)
  end

  it "refuses a file over the 8 MB send limit without reading it" do
    act_as(client)
    big = Tempfile.new([ "big", ".pdf" ]).tap { |tmp| tmp.write("%PDF-1.4\n" + ("0" * PayrollSubmissions::FileSet::SOURCE_FILE_LIMIT)); tmp.close }
    expect(PayrollSubmissions::HoursReportDates).not_to receive(:call)
    check(Rack::Test::UploadedFile.new(big.path, "application/pdf", true, original_filename: "big.pdf"))

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to eq("big.pdf is larger than 8 MB. Choose a smaller file.")
  end

  it "asks for a file when none came" do
    act_as(client)
    post path, headers: { "X-Company-Id" => company.id.to_s }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).not_to have_key("data")
  end

  it "refuses a client whose payroll files are turned off" do
    company.update!(payroll_intake_source_types: [])
    act_as(client)
    check(report("hours.pdf", Date.new(2026, 11, 2), Date.new(2026, 11, 15)))

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).not_to have_key("data")
  end

  it "is throttled per signed-in person" do
    throttle = Rack::Attack.throttles.fetch("hours_report_check/session")
    key = ->(method, url) { throttle.block.call(Rack::Attack::Request.new(Rack::MockRequest.env_for(url, method: method, "REMOTE_ADDR" => "203.0.113.9"))) }

    expect(throttle.limit).to eq(20)
    expect(key.call("POST", path)).to be_present
    expect(key.call("POST", "#{path}.json")).to be_present
    expect(key.call("GET", path)).to be_nil
    expect(key.call("POST", "/api/v1/client/payroll_submission_periods/#{ref}/submissions")).to be_nil
  end

  it "only checks for clients who send an hours report" do
    company.update!(payroll_intake_source_types: [ "cornerstone_workbook" ])
    act_as(client)
    check(report("hours.pdf", Date.new(2026, 11, 2), Date.new(2026, 11, 15)))

    expect(response).not_to have_http_status(:ok)
    expect(response.parsed_body).not_to have_key("data")
  end

  it "refuses another company" do
    manual_biweekly_schedule!(other_company)
    act_as(client)
    check(report("hours.pdf", Date.new(2026, 11, 2), Date.new(2026, 11, 15)), other_company)

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).not_to have_key("data")
  end

  it "refuses a view-only client" do
    act_as(viewer)
    check(report("hours.pdf", Date.new(2026, 11, 2), Date.new(2026, 11, 15)))

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("client_view_only")
  end

  it "refuses an employee and staff" do
    employee_user = create(:user, company: company, organization: org, role: "employee")
    [ employee_user, staff ].each do |user|
      act_as(user)
      check(report("hours.pdf", Date.new(2026, 11, 2), Date.new(2026, 11, 15)))

      expect(response).to have_http_status(:forbidden), user.role
      expect(response.parsed_body).not_to have_key("data")
    end
  end
end
