# frozen_string_literal: true

require "rails_helper"

# PDFs crafted to hang pdf-reader 2.15.1 or use up its memory (issue #1538),
# sent through the real upload paths that read client PDFs. Each must be
# refused quickly with the message that path gives any unreadable file.
# 2.15.1 never returned on any of them.
RSpec.describe "Crafted PDF uploads", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  # Seconds a request may take. The bomb inflates 200 MB before it is
  # refused, which takes well under a second; the others are instant.
  def limit = 10

  def upload(bytes, name = "report.pdf")
    file = Tempfile.new([ "crafted", ".pdf" ]).tap { |tmp| tmp.binmode; tmp.write(bytes); tmp.close }
    (@crafted ||= []) << file
    Rack::Test::UploadedFile.new(file.path, "application/pdf", true, original_filename: name)
  end

  after { @crafted&.each(&:unlink) }

  def within_limit
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Timeout.timeout(limit * 3) { yield }
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < limit
  end

  describe "client hours report check" do
    let(:company) { create(:company, payroll_intake_source_types: [ "mosa_revel" ]) }
    let(:client) { create(:user, company: company, organization: company.organization, role: "client") }

    before do
      travel_to Time.zone.parse("2026-11-17 02:00:00 UTC")
      manual_biweekly_schedule!(company)
      create(:pay_period, company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20))
      CompanyAssignment.create!(user: client, company: company)
      allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(client)
      allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(client.id)
    end

    after { travel_back }

    CraftedPdf.all.each do |name, bytes|
      it "says nothing about the #{name} PDF" do
        file = upload(bytes, "payroll_2026-11-02_00-00_to_2026-11-15_23-59.pdf")
        within_limit do
          post "/api/v1/client/payroll_submission_periods/2026-11-02_2026-11-15/check_hours_report",
            params: { revel_payroll: file }, headers: { "X-Company-Id" => company.id.to_s }
        end

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("data")).to eq("start_date" => nil, "end_date" => nil, "matches" => nil)
      end
    end
  end

  describe "QuickBooks original stubs" do
    let(:company) { create(:company, historical_payroll_enabled: true) }
    let(:admin) { create(:user, company: company, organization: company.organization, role: "admin") }

    before do
      allow_any_instance_of(Api::V1::Admin::QuickbooksStubUploadsController).to receive(:current_user).and_return(admin)
      allow(CompanyFeatures).to receive(:for).with(company).and_return(instance_double(CompanyFeatures, employee_portal_feature?: true))
      allow(R2StorageService).to receive(:new).and_return(instance_double(R2StorageService, upload: true, delete: true))
    end

    {
      "huge xref count" => "Use the QuickBooks PDF, not a scan.",
      "decompression bomb" => "Use the QuickBooks PDF, not a scan.",
      # No catalog can be read from it, so it has no pages.
      "endless object stream" => "Choose a PDF with 1 to 50 pages."
    }.each do |name, message|
      it "refuses the #{name} PDF" do
        file = upload(CraftedPdf.all.fetch(name), "source.pdf")
        expect do
          within_limit do
            post "/api/v1/admin/quickbooks_stub_upload/preview", params: { upload: file }, headers: { "X-Company-Id" => company.id.to_s }
          end
        end.not_to change(EmployeeDocument, :count)

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("error")).to eq(message)
      end
    end
  end

  describe "Revel payroll import" do
    let(:company) { create(:company, payroll_intake_source_types: [ "mosa_revel" ]) }
    let(:admin) { create(:user, company: company, role: "admin") }
    let(:pay_period) { create(:pay_period, company: company, status: "draft") }

    before do
      allow_any_instance_of(Api::V1::Admin::PayrollImportsController).to receive(:current_user).and_return(admin)
      allow_any_instance_of(Api::V1::Admin::PayrollImportsController).to receive(:current_company_id).and_return(company.id)
      CompanyWorkweek.create!(company: company, starts_on_weekday: pay_period.start_date.wday, starts_at_minutes: 0,
        timezone: "Pacific/Guam", effective_on: pay_period.start_date, source: "operator_confirmed",
        confirmation_status: "confirmed", confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed for request test")
      allow(R2StorageService).to receive(:new).and_return(instance_double(R2StorageService, upload: true, delete: true))
    end

    {
      "huge xref count" => "Failed to parse files. Check the uploaded files and try again.",
      "decompression bomb" => "Failed to parse files. Check the uploaded files and try again.",
      "endless object stream" => "We couldn’t find the Revel payroll table. Export the Payroll report from Revel and upload the original PDF."
    }.each do |name, message|
      it "refuses the #{name} PDF" do
        file = upload(CraftedPdf.all.fetch(name), "payroll_#{pay_period.start_date}_to_#{pay_period.end_date}.pdf")
        expect do
          within_limit { post "/api/v1/admin/pay_periods/#{pay_period.id}/preview_import", params: { pdf_file: file } }
        end.not_to change(PayrollImportRecord, :count)

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("error")).to eq(message)
      end
    end
  end
end
