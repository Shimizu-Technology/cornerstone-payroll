# frozen_string_literal: true

require "rails_helper"

# p3.07 (#880): under enforced row-level security as the runtime role, pay
# stub requests and links belong to one company. Another company's rows are
# invisible and can't be written into, so a dismissal or a link lookup aimed
# at them is the same not-found answer as a missing row.
RSpec.describe "Worker statement delivery RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org) { create(:organization, slug: "stub-rls-org-#{SecureRandom.hex(4)}") }
  let!(:company_a) { demo_company("a") }
  let!(:company_b) { demo_company("b") }
  let!(:admin) { create(:user, role: :org_admin, organization: org, company: company_a) }
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a, department: nil, first_name: "Ana") } }
  let!(:employee_b) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_b, department: nil, first_name: "Ben") } }
  let(:delivery) { WorkerStatements::Delivery.new }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    [ company_a, company_b ].each do |company|
      TenantScope.with_company(company.id) do
        company.client_operating_profiles.create!(
          effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
          employee_portal_enabled: true, options: { "employee_portal" => { "features" => { "stubs" => true } } }
        )
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      end
      activate_employee_app!(company, actor: admin)
    end
    enforce_as_runtime_role!
  end

  def demo_company(key)
    create(:company,
      organization: org,
      name: "Stub RLS Demo #{key.upcase}",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "stub-rls-#{key}-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "stub-rls-#{key}" })
  end

  def seed!(company, employee)
    TenantScope.with_company(company.id) do
      request = WorkerStatementRequest.create!(company: company, employee: employee)
      link = WorkerStatementLink.create!(
        company: company, employee: employee, origin: "staff", sent_by_user: admin, statement_ref: "1",
        pay_date: Date.new(2026, 11, 27), recipient_digest: "a" * 64, token_digest: Digest::SHA256.hexdigest("token-#{company.id}"),
        expires_at: 1.day.from_now, max_uses: 3, email_status: "sent", emailed_at: Time.current
      )
      [ request, link ]
    end
  end

  it "keeps requests and links inside the scoped company" do
    request_a, link_a = seed!(company_a, employee_a)
    request_b, link_b = seed!(company_b, employee_b)

    TenantScope.with_company(company_a.id) do
      expect(WorkerStatementRequest.pluck(:id)).to eq([ request_a.id ])
      expect(WorkerStatementLink.pluck(:id)).to eq([ link_a.id ])
      expect(WorkerStatementRequest.where(id: request_b.id)).to be_empty

      payload = delivery.help_payload(company: company_a, actor: admin, scope: :staff)
      expect(payload[:requests].map { |row| row[:id] }).to eq([ request_a.id.to_s ])
      expect do
        delivery.dismiss_request!(company: company_a, request_id: request_b.id, reason: "Wrong company", scope: :staff,
          authorize: ->(_locked) { admin })
      end.to raise_error(Timekeeping::Kiosk::NotFoundError) { |error| expect(error.code).to eq("request_not_found") }
      expect { WorkerStatements::LinkAccess.new(link_id: link_b.id).summary }.to raise_error(ActiveRecord::RecordNotFound)

      expect do
        ApplicationRecord.transaction(requires_new: true) do
          # Raw SQL: the model's own validation can't even see Employee B here.
          connection.execute(<<~SQL.squish)
            INSERT INTO worker_statement_requests (company_id, employee_id, created_at, updated_at)
            VALUES (#{company_b.id}, #{employee_b.id}, now(), now())
          SQL
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      expect(WorkerStatementLink.where(id: link_b.id).update_all(use_count: 3)).to eq(0)
    end

    # The token lookup is the only system read, and it returns just the ids.
    expect(WorkerStatements::LinkAccess.resolve("token-#{company_b.id}")).to be_nil
    TenantScope.with_company(company_b.id) do
      expect(WorkerStatementRequest.find(request_b.id).status).to eq("open")
      expect(WorkerStatementLink.find(link_b.id).use_count).to eq(0)
    end
  end

  it "resolves a link token to its own company only through the narrow system lookup" do
    token = WorkerStatementLink.generate_token
    missing_token = WorkerStatementLink.generate_token
    link, missing = TenantScope.with_company(company_b.id) do
      period = create(:pay_period, :committed, company: company_b, start_date: Date.new(2026, 11, 9), end_date: Date.new(2026, 11, 22),
        pay_date: Date.new(2026, 11, 27))
      item = create(:payroll_item, pay_period: period, employee: employee_b, gross_pay: 500, net_pay: 400)
      document = EmployeeDocument.create!(company_id: company_b.id, payroll_item: item, revision: 1, status: "posted",
        storage_key: "employee_documents/test/rls-#{item.id}-1.pdf", sha256: Digest::SHA256.hexdigest("pdf"), posted_at: Time.current,
        payment_line: "Direct deposit")
      { token => document.id.to_s, missing_token => "qb-7" }.map do |raw, ref|
        WorkerStatementLink.create!(
          company: company_b, employee: employee_b, origin: "staff", sent_by_user: admin, statement_ref: ref,
          pay_date: Date.new(2026, 11, 27), recipient_digest: "b" * 64, token_digest: WorkerStatementLink.digest(raw),
          expires_at: 1.day.from_now, max_uses: 3, email_status: "sent", emailed_at: Time.current
        )
      end
    end

    expect(WorkerStatements::LinkAccess.resolve(token)).to eq([ link.id, company_b.id ])
    expect(WorkerStatements::LinkAccess.resolve("#{token[0..-2]}!")).to be_nil
    TenantScope.with_company(company_b.id) do
      summary = WorkerStatements::LinkAccess.new(link_id: link.id).summary
      expect(summary).to include(employer: company_b.name, first_name: "Ben", pay_date: "2026-11-27")
      # A link whose pay stub isn't there names nothing (p5.03).
      expect(WorkerStatements::LinkAccess.new(link_id: missing.id).summary).to eq(
        state: "inactive", message: WorkerStatements::LinkAccess::UNAVAILABLE.fetch("inactive"), uses_left: 0
      )
    end
  end
end
