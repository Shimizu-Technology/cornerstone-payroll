# frozen_string_literal: true

require "rails_helper"

# AP-8: a real, active company running live payroll gets separation previews
# and final pay rehearsals only while timekeeping.final_pay_rehearsal is on for
# it, on top of Phone clock and cutoff notices. Off (the default) every endpoint is a 404, and
# turning it off again hides the recorded evidence without deleting it.
RSpec.describe "Final pay rehearsal for a real company that opts in", type: :request do
  include EmployeeLinkHelpers
  include NativeTimePayFixture
  include FinalPayRealCompanyHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:key) { ModuleSwitch::FINAL_PAY_REHEARSAL_KEY }
  let(:organization) { create(:organization) }
  let(:company) { real_final_pay_company!(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_ap8_admin") }

  around do |example|
    travel_to(guam.local(2026, 12, 20, 9)) { example.run }
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    ensure_verified_test_tax_years(2026)
    turn_real_phone_clock_on!(company, admin)
    [ ModuleSwitch::CUTOFF_CONTROLS_KEY, ModuleSwitch::CLOCK_RULES_KEY ].each { |sibling| turn_module_on!(company, admin, sibling) }
  end

  def headers(user = admin, target: company)
    { "X-Company-Id" => target.id.to_s, "X-Organization-Id" => organization.id.to_s, "CONTENT_TYPE" => "application/json" }
      .merge(bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true))
  end

  def body = response.parsed_body

  # Every endpoint, each with input that works while the switch is on.
  def endpoints(worker, run_id, rehearsal_id)
    root = "/api/v1/admin/employees/#{worker.id}"
    base = "#{root}/final_pay_rehearsals"
    at = guam.local(2026, 12, 14, 10).iso8601
    {
      "preview" => [ :get, "#{root}/separation_preview", { effective_date: "2026-12-11", separation_kind: "discharge" } ],
      "index" => [ :get, base, {} ],
      "show" => [ :get, "#{base}/#{rehearsal_id}", {} ],
      "create" => [ :post, base, { pay_period_id: run_id, separation_kind: "discharge" } ],
      "delivery" => [ :post, "#{base}/#{rehearsal_id}/delivery", { method: "paper_check", delivered_at: at, reference: "CHK-1042" } ],
      "dispute" => [ :post, "#{base}/#{rehearsal_id}/dispute", { total_claimed_cents: 100_000, conceded_amount_cents: 80_000, unconditional: true } ],
      "worker notice" => [ :post, "#{base}/#{rehearsal_id}/notices", { recipient: "worker", recorded_at: at, reference: "Letter 1" } ],
      "director notice" => [ :post, "#{base}/#{rehearsal_id}/notices", { recipient: "director_of_labor", recorded_at: at, reference: "Letter 2" } ],
      "conceded_payment" => [ :post, "#{base}/#{rehearsal_id}/conceded_payment",
        { amount_cents: 80_000, method: "paper_check", delivered_at: at, reference: "CHK-2001", unconditional: true } ],
      "resolution" => [ :post, "#{base}/#{rehearsal_id}/resolution",
        { resolution_kind: "paid_in_full", note: "Remaining wages paid after review", reference: "Case 55" } ]
    }
  end

  def call!(request, with: headers)
    verb, path, params = request
    verb == :get ? get(path, params: params, headers: with) : post(path, params: params.to_json, headers: with)
  end

  # Every endpoint refused, with no pay figure in the answer.
  def expect_all_refused(requests, with:, status: :forbidden)
    requests.each do |name, request|
      call!(request, with: with)
      expect(response).to have_http_status(status), "#{name}: #{response.status} #{response.body}"
      expect(response.body).not_to match(/gross|_cents|pay_rate|earned_time/i), name
    end
  end

  def expect_all_switched_off(requests)
    requests.each do |name, request|
      call!(request)
      expect(response).to have_http_status(:not_found), "#{name}: #{response.status} #{response.body}"
      expect(body["code"]).to eq("module_switched_off"), name
      expect(response.body).not_to match(/gross|_cents|pay_rate/i), name
    end
  end

  def evidence
    TenantScope.as_system(reason: "AP-8 evidence check") do
      [ TimekeepingFinalPayRehearsal, TimekeepingFinalPayRehearsalEvent ].map do |model|
        model.where(company_id: company.id).order(:id).map(&:attributes)
      end
    end
  end

  it "is a 404 on every endpoint while off, works end to end while on, and hides kept evidence when turned off again" do
    (ana, ben), run = separated_workers_on_final_run!(company, admin, %w[Ana Ben])

    # Phone clock, cutoff notices and clock rules are all on; only this switch is off.
    expect_all_switched_off(endpoints(ana, run.id, 1))
    expect(evidence).to eq([ [], [] ])

    turn_module_on!(company, admin)
    call!(endpoints(ana, run.id, 0)["preview"])
    expect(response).to have_http_status(:ok), response.body
    expect(body.dig("separation_preview", "earned_time", "day_count")).to eq(5)

    call!(endpoints(ana, run.id, 0)["create"])
    expect(response).to have_http_status(:created), response.body
    anas = body.dig("final_pay_rehearsal", "id")
    call!(endpoints(ana, run.id, anas)["delivery"])
    expect(response).to have_http_status(:ok), response.body
    expect(body.dig("final_pay_rehearsal", "delivery", "on_time")).to be(true)

    call!(endpoints(ben, run.id, 0)["create"])
    bens = body.dig("final_pay_rehearsal", "id")
    [ "dispute", "worker notice", "director notice", "conceded_payment", "resolution" ].each do |step|
      call!(endpoints(ben, run.id, bens)[step])
      expect(response).to have_http_status(:ok), "#{step}: #{response.body}"
    end
    expect(body.dig("final_pay_rehearsal", "status")).to eq("resolved")
    %w[index show].each do |read|
      call!(endpoints(ben, run.id, bens)[read])
      expect(response).to have_http_status(:ok), read
    end

    before_off = evidence
    expect(before_off.map(&:size)).to eq([ 2, 8 ])
    turn_module_off!(company, admin)
    expect_all_switched_off(endpoints(ana, run.id, anas))
    expect_all_switched_off(endpoints(ben, run.id, bens))
    expect(evidence).to eq(before_off)

    turn_module_on!(company, admin)
    call!(endpoints(ben, run.id, bens)["show"])
    expect(body.dig("final_pay_rehearsal", "events").size).to eq(6)
  end

  it "turns on and off from the module switches screen, audited, and closes with Phone clock through cutoff notices" do
    path = "/api/v1/admin/companies/#{company.id}/module_switches"
    get path, headers: headers
    row = body.fetch("modules").find { |item| item["key"] == key }
    expect(row).to include("label" => "Final pay rehearsal", "on" => false, "parent_label" => "Timekeeping cutoff notices & reminders", "parent_on" => true,
      "activation_blocker" => nil, "owning_module" => "company.timekeeping")

    turn_module_on!(company, admin)
    expect(AuditLog.where(company_id: company.id, action: "module_switch#turned_on").last.metadata).to include("key" => key)
    turn_module_off!(company, admin, ModuleSwitch::PHONE_CLOCK_KEY)
    expect(ModuleSwitch.on?(company, key)).to be(false)
    closed = CompanyModuleSwitch.where(company_id: company.id, key: key).sole
    expect(closed.off_reason).to start_with("Parent timekeeping.phone_clock turned off")
    expect(AuditLog.where(company_id: company.id, action: "module_switch#turned_off").map { |log| log.metadata["key"] }).to include(key)
  end

  it "can be turned on only for an active live company with cutoff notices on, and closes with them" do
    first = "Turn on Timekeeping cutoff notices & reminders first"
    no_clock = real_final_pay_company!(organization: organization, name: "No Clock Co")
    expect { turn_module_on!(no_clock, User.find(admin.id)) }.to raise_error(ModuleSwitch::Invalid, first)

    turn_module_on!(company, admin)
    turn_module_off!(company, admin, ModuleSwitch::CUTOFF_CONTROLS_KEY)
    expect([ key, ModuleSwitch::PHONE_CLOCK_KEY ].map { |name| ModuleSwitch.on?(company, name) }).to eq([ false, true ])
    expect(Timekeeping::FinalPayRehearsal.enabled_for?(company)).to be(false)
    expect { turn_module_on!(company, admin) }.to raise_error(ModuleSwitch::Invalid, first)

    company.update!(active: false)
    expect { turn_module_on!(company, admin) }.to raise_error(ModuleSwitch::Invalid, ModuleSwitch::FINAL_PAY_REHEARSAL_READINESS_BLOCKER)
    get "/api/v1/admin/companies/#{company.id}/module_switches", headers: headers
    expect(response).to have_http_status(:ok), response.body
    row = body.fetch("modules").find { |item| item["key"] == key }
    expect(row["activation_blocker"]).to eq(ModuleSwitch::FINAL_PAY_REHEARSAL_READINESS_BLOCKER)
  end

  describe "who can use it while the company is opted in" do
    let(:requests) { endpoints(@worker, @run.id, @rehearsal_id) }

    before do
      (@worker,), @run = separated_workers_on_final_run!(company, admin, %w[Ana])
      turn_module_on!(company, admin)
      call!(endpoints(@worker, @run.id, 0)["create"])
      expect(response).to have_http_status(:created), response.body
      @rehearsal_id = body.dig("final_pay_rehearsal", "id")
      @before = evidence
    end

    after { expect(evidence).to eq(@before) }

    it "refuses a time supervisor, a client and a worker login on every endpoint" do
      supervisor = create(:user, role: :time_supervisor, organization: organization, company: company, clerk_id: "user_ap8_supervisor")
      CompanyAssignment.create!(user: supervisor, company: company)
      client = create(:user, :with_client_assignment, role: :client, organization: organization, company: company, clerk_id: "user_ap8_client")
      worker_login = create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_ap8_worker")
      [ supervisor, client, worker_login ].each { |user| expect_all_refused(requests, with: headers(user)) }
    end

    it "refuses a Sign in as session and a View As grant on every endpoint" do
      acting = headers.merge(bearer(admin.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, act: { "sub" => "user_impersonator" }))
      expect_all_refused(requests, with: acting)

      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id, company: company))
      expect_all_refused(requests, with: headers)
    end

    it "keeps an opted-in company's rehearsal out of every other company, its own firm's and another firm's" do
      index = requests.slice("index").values.sole
      others = requests.except("index")

      # The same administrator, on a sibling company that also opted in.
      sibling = real_final_pay_company!(organization: organization, name: "Sibling Client")
      turn_real_phone_clock_on!(sibling, User.find(admin.id))
      turn_final_pay_on!(sibling, User.find(admin.id))
      expect_all_refused(others, with: headers(target: sibling), status: :not_found)
      call!(index, with: headers(target: sibling))
      expect(body).to eq("final_pay_rehearsals" => [])

      # Another firm's administrator, opted in at their own company.
      other_organization = create(:organization)
      other = real_final_pay_company!(organization: other_organization, name: "Other Firm Client")
      other_admin = create(:user, role: :org_admin, organization: other_organization, company: other, clerk_id: "user_ap8_other")
      turn_real_phone_clock_on!(other, other_admin)
      turn_final_pay_on!(other, other_admin)
      own = headers(other_admin, target: other).merge("X-Organization-Id" => other_organization.id.to_s)
      expect_all_refused(others, with: own, status: :not_found)
      requests.each do |name, request|
        call!(request, with: own.merge("X-Company-Id" => company.id.to_s))
        expect(response.status).to be_in([ 403, 404 ]), "#{name}: #{response.status} #{response.body}"
        expect(response.body).not_to match(/gross|_cents|pay_rate|earned_time/i), name
      end
    end
  end

  describe ".opted_in? and .enabled_for?" do
    let(:service) { Timekeeping::FinalPayRehearsal }

    it "follows the switch for an active real company, the same from preloaded activations" do
      expect(service.opted_in?(nil)).to be(false)
      expect([ service.opted_in?(company), service.enabled_for?(company) ]).to eq([ false, false ])
      turn_module_on!(company, admin)
      activations = ModuleSwitch.open_activations(company)
      expect([ service.opted_in?(company), service.enabled_for?(company) ]).to eq([ true, true ])
      expect(service.enabled_for?(company, activations: activations)).to be(true)
      expect(service.enabled_for?(company, activations: activations.except(key))).to be(false)
      expect(service.enabled_for?(company, activations: activations.except(ModuleSwitch::PHONE_CLOCK_KEY))).to be(false)
      company.update_columns(active: false)
      expect([ service.opted_in?(company.reload), service.enabled_for?(company) ]).to eq([ false, false ])
    end

    it "keeps a demo company on Phone clock alone" do
      demo = native_pay_company!(organization: organization)
      expect([ service.opted_in?(demo), service.enabled_for?(demo) ]).to eq([ true, false ])
      native_pay_setup!(demo, User.find(admin.id))
      expect(service.enabled_for?(demo)).to be(true)
    end
  end
end
