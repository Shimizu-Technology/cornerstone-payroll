# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClientDocumentAccess do
  let(:company) { create(:company) }
  let(:staff) { create(:user, company: company, role: "accountant") }
  let(:uploader) { create(:user, :with_client_assignment, company: company, role: "client") }
  let(:colleague) { create(:user, :with_client_assignment, company: company, role: "client") }

  def show_sensitive!
    company.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today - 1, version: 1, offering: "payroll_portals", hours_source: "manual",
      client_portal_enabled: true, options: { client_portal: { sensitive_documents_visible: true } }
    )
  end

  def document(category, by: staff, **attrs)
    create(:client_document, company: company, uploaded_by: by, category: category, shared_by_staff: by == staff, **attrs)
  end

  # The scope and the loaded-record check must never disagree.
  def expect_access(record, user, expected)
    access = described_class.new(company: company, user: user)
    expect(access.visible?(record)).to be(expected), "visible? for #{record.category}"
    expect(access.scope.exists?(record.id)).to be(expected), "scope for #{record.category}"
  end

  ClientDocument::CATEGORIES.each do |category|
    it "applies the rule to a shared #{category} file with the setting off and on" do
      record = document(category)
      expect_access(record, colleague, described_class::PRIVATE_CATEGORIES.exclude?(category))
      show_sensitive!
      expect_access(record, colleague, category != "identity")
      expect_access(record, nil, category != "identity")
    end
  end

  it "lets a client user see their own private upload, and nobody else" do
    described_class::PRIVATE_CATEGORIES.each do |category|
      record = document(category, by: uploader)
      expect_access(record, uploader, true)
      expect_access(record, colleague, false)
      expect_access(record, nil, false)
    end
  end

  it "doesn't treat a file shared by staff as the user's own, even if that person is now a client user" do
    record = document("identity", by: uploader, shared_by_staff: true)
    expect_access(record, uploader, false)
  end

  it "never shows a staff-only file or another company's file" do
    expect_access(document("misc", by: uploader, visible_to_client: false), uploader, false)
    expect_access(create(:client_document, uploaded_by: uploader), uploader, false)
  end

  it "ignores a staff user, so their own upload isn't an exception" do
    expect_access(document("identity"), staff, false)
  end

  it "keeps the caller's filters when it adds the uploader exception" do
    own = document("identity", by: uploader, archived_at: Time.current)
    expect(described_class.new(company: company, user: uploader).scope(ClientDocument.active)).not_to include(own)
  end
end
