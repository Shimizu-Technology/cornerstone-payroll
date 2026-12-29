# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollHistoryQuery do
  let(:company) { create(:company, client_payroll_approval_required: true) }
  let(:period) { create(:pay_period, :approved, company: company) }

  def review(for_period: period, **attrs)
    for_period.payroll_review_packages.create!(company: for_period.company, revision: 1, schema_version: 1,
      calculation_checksum: "a" * 64, calculation_snapshot: {}, source_manifest: {}, generated_at: Time.current, **attrs)
  end

  it "removes a published run from client history when review is disabled" do
    package = review(published_at: Time.current)
    expect(described_class.new(company_id: company.id, params: {}, audience: :client).call.data.map { |row| row[:id] }).to include(period.id)
    company.update!(client_payroll_approval_required: false)
    expect(described_class.new(company_id: company.id, params: {}, audience: :client).call.data).to be_empty
    expect(package.reload.published_at).to be_present
  end

  [ true, false ].each do |required|
    it "hides Commit during a pending change request with required approval #{required}" do
      company.update!(client_payroll_approval_required: required)
      review(published_at: Time.current,
        changes_requested_at: Time.current, changes_requested_by: create(:user, company: company, role: "client"), change_request_note: "Add hours")
      row = described_class.new(company_id: company.id, params: {}).call.data.first
      expect(row[:capabilities][:commit]).to be(false)
    end
  end

  describe "staff approval status" do
    let(:published_at) { Time.current.change(usec: 0) }
    let(:client) { create(:user, company: company, role: "client") }

    def staff_history(**params)
      described_class.new(company_id: company.id, params: params, include_client_files_status: true).call.data
    end

    it "shows that approval is required before a package exists" do
      period

      expect(staff_history.sole).to include(client_payroll_approval_required: true, payroll_review: nil)
    end

    it "distinguishes an unpublished package from a published one awaiting approval" do
      package = review
      expect(staff_history.sole.fetch(:payroll_review)).to eq(
        status: "pending", published_at: nil, approval_method: nil, change_request_open: false
      )

      package.update!(published_at: published_at)
      expect(staff_history.sole.fetch(:payroll_review)).to eq(
        status: "pending", published_at: published_at, approval_method: nil, change_request_open: false
      )
    end

    it "shows an open change request without exposing its note or author" do
      review(published_at: published_at, changes_requested_at: published_at,
        changes_requested_by: client, change_request_note: "Please add my hours")

      expect(staff_history.sole.fetch(:payroll_review)).to eq(
        status: "changes_requested", published_at: published_at, approval_method: nil, change_request_open: true
      )
    end

    %w[client_portal cornerstone_override].each do |method|
      it "shows #{method} approval without exposing approval evidence" do
        override = method == "cornerstone_override"
        approver = override ? create(:user, company: company, role: "admin") : client
        acknowledgement = override ? PayrollReviewPackage::OVERRIDE_ACKNOWLEDGEMENT : PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT
        review(status: "approved", published_at: published_at, approved_at: published_at, approved_by: approver,
          approval_recorded_by: approver, approval_method: method, approval_acknowledgement: acknowledgement,
          approval_notes: "Internal notes", override_reason: override ? "Approved at client request" : nil)

        expect(staff_history.sole.fetch(:payroll_review)).to eq(
          status: "approved", published_at: published_at, approval_method: method, change_request_open: false
        )
      end
    end

    it "shows the run does not require client approval when the company has disabled it" do
      company.update!(client_payroll_approval_required: false)
      period

      expect(staff_history.sole).to include(client_payroll_approval_required: false, payroll_review: nil)
    end

    it "omits approval fields from voided and unapproved runs" do
      review(published_at: published_at)
      period.update_columns(correction_status: "voided")
      draft = create(:pay_period, company: company, start_date: Date.new(2024, 1, 15), end_date: Date.new(2024, 1, 28), pay_date: Date.new(2024, 2, 2))
      review(for_period: draft, published_at: published_at)

      expect(staff_history.map { |row| row[:id] }).to contain_exactly(period.id, draft.id)
      staff_history.each { |row| expect(row.keys).not_to include(:client_payroll_approval_required, :payroll_review) }
    end

    it "omits other companies' runs and reviews" do
      period
      other = create(:pay_period, :approved)
      review(for_period: other, published_at: published_at)

      expect(staff_history.sole).to include(id: period.id, payroll_review: nil)
    end

    it "keeps approval fields behind the staff option even if the caller enables it for a client" do
      review(published_at: published_at)

      [ {}, { audience: :client, client_actor: client, include_client_files_status: true } ].each do |options|
        row = described_class.new(company_id: company.id, params: {}, **options).call.data.sole
        expect(row.keys).not_to include(:client_payroll_approval_required, :payroll_review)
      end
    end

    it "reads reviews in one company-scoped query for a page of any size" do
      staff = create(:user, company: company, role: "admin")
      review(published_at: published_at, generated_by: staff)
      3.times do |index|
        start_date = period.start_date + (index + 1).weeks * 2
        another = create(:pay_period, :approved, company: company, start_date: start_date, end_date: start_date + 13.days, pay_date: start_date + 18.days)
        review(for_period: another, published_at: published_at, generated_by: staff)
      end

      totals = [ 1, 4 ].map do |page_size|
        reads = []
        capture = ->(*, payload) { reads << payload if payload[:sql].start_with?("SELECT", "WITH") && payload[:name] != "SCHEMA" }
        rows = ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { staff_history(per_page: page_size) }
        expect(rows.size).to eq(page_size)
        review_sql = reads.select { |payload| payload[:name] == "PayrollReviewPackage Load" }.sole.fetch(:sql)
        expect(review_sql).to match(/WHERE .*"payroll_review_packages"\."company_id"/)
        expect(review_sql).not_to include('"calculation_snapshot"')
        reads.size
      end
      expect(totals.last).to eq(totals.first)
    end
  end
end
