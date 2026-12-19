# frozen_string_literal: true

require "rails_helper"
require "timeout"

# Saved-payee writes and the seeder all take the check write lock
# (organization, then company) first, so two of them for one company never
# interleave and none deadlocks with an organization transfer. These specs
# hold the lock (or pause a seeder that holds it) on one connection and prove
# the other write waits, then sees the committed result instead of failing on
# the unique name or deadlocking.
RSpec.describe "Saved payee writes running at the same time", :postgres_concurrency, type: :request do
  self.use_transactional_tests = false

  let!(:company) { create(:company) }
  let!(:first_user) { create(:user, company: company, organization: company.organization, role: "admin") }
  let!(:second_user) { create(:user, company: company, organization: company.organization, role: "admin") }

  before do
    [ Api::V1::Admin::CheckPayeesController, Api::V1::Admin::CheckPaymentTemplatesController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_user).and_return(second_user)
    end
  end

  after do
    NonEmployeeCheck.where(company: company).delete_all
    CheckPaymentTemplate.where(company: company).delete_all
    CheckPayee.where(company: company).delete_all
    with_audit_log_owner_escape_hatch { AuditLog.where(company: company).delete_all }
    first_user.delete
    second_user.delete
    company.delete
    company.organization.delete
  end

  it "returns the payee another user just added under the same name, instead of a duplicate-name error" do
    created_first = nil
    response = request_while_company_locked(:post, "/api/v1/admin/check_payees",
      check_payee: { name: "acme  supply", default_check_type: "vendor" }) do
      created_first = CheckPayee.create!(company: company, name: "ACME Supply", created_by_user: first_user,
        updated_by_user: first_user)
    end

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("existing" => true)
    expect(response.parsed_body["check_payee"]).to include("id" => created_first.id, "name" => "ACME Supply")
    expect(CheckPayee.where(company: company).count).to eq(1)
  end

  it "still refuses the name when the payee another user just added was deactivated" do
    response = request_while_company_locked(:post, "/api/v1/admin/check_payees", check_payee: { name: "ACME Supply" }) do
      CheckPayee.create!(company: company, name: "ACME Supply", active: false, deactivated_at: Time.current)
    end

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["errors"].join(" ")).to include("reactivate it instead")
    expect(CheckPayee.where(company: company).count).to eq(1)
  end

  it "makes a payee rename wait for a seeding run, which saves its names without aborting" do
    2.times do
      create(:non_employee_check, company: company, payable_to: "Island Supply", check_type: "vendor", payment_period_type: "none")
    end
    other = CheckPayee.create!(company: company, name: "Harbor Vendor")
    seeder = CheckPayees::Seeder.new(company: company)

    after_snapshot = Queue.new
    release_seeder = Queue.new
    seeder_pid = Queue.new
    allow(seeder).to receive(:candidates).and_wrap_original do |candidates|
      after_snapshot << true
      Timeout.timeout(10) { release_seeder.pop }
      candidates.call
    end

    seeder_thread = Thread.new do
      ApplicationRecord.connection_pool.with_connection do |connection|
        seeder_pid << connection.raw_connection.backend_pid
        seeder.call(apply: true)
      end
    end
    pid = Timeout.timeout(10) { seeder_pid.pop }
    # The seeder now holds the company lock and has read the known names.
    Timeout.timeout(10) { after_snapshot.pop }

    rename_thread = start_request(:patch, "/api/v1/admin/check_payees/#{other.id}",
      check_payee: { name: "island supply", lock_version: other.lock_version })
    wait_until_blocked_by(pid, rename_thread)
    expect(rename_thread).to be_alive

    release_seeder << true
    expect(Timeout.timeout(10) { seeder_thread.value }.except(:candidates)).to eq(created: [ "Island Supply" ], existing: [], invalid: [])

    rename = Timeout.timeout(10) { rename_thread.value }
    expect(rename[:response]).to have_http_status(:unprocessable_entity)
    expect(rename[:response].parsed_body["errors"].join(" ")).to include("already a saved payee")
    expect(CheckPayee.where(company: company).order(:id).pluck(:name)).to eq([ "Harbor Vendor", "Island Supply" ])
  ensure
    release_seeder&.push(true)
    seeder_thread&.join(10)
    rename_thread&.join(10)
  end

  # An organization transfer locks the organization FOR UPDATE and then the
  # company. A saved-payee write takes the same order (organization FOR KEY
  # SHARE, then the company), so it waits at the organization instead of
  # holding the company while its audit row waits on the organization.
  it "waits behind a transfer that holds the organization, then saves, without a deadlock" do
    request_thread = nil
    ApplicationRecord.transaction do
      # Long enough to cover deadlock detection; a wait on the request's
      # company lock would fail here instead of hanging.
      ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '5s'")
      OrganizationLock.acquire!(company.organization_id, mode: "FOR UPDATE")
      request_thread = start_request(:post, "/api/v1/admin/check_payees",
        check_payee: { name: "Island Supply", default_check_type: "vendor" })
      wait_until_blocked_by(ApplicationRecord.connection.raw_connection.backend_pid, request_thread)
      expect(request_thread).to be_alive

      # The transfer's next step: the company row, still free.
      Company.lock.find(company.id)
    end

    response = Timeout.timeout(10) { request_thread.value }[:response]
    expect(response).to have_http_status(:created), response.body
    payee = CheckPayee.where(company: company).sole
    expect(payee).to have_attributes(name: "Island Supply", default_check_type: "vendor")
    expect(AuditLog.where(company: company, action: "check_payees.created", record_id: payee.id).count).to eq(1)
  ensure
    request_thread&.join(10)
  end

  it "makes a seeding run wait behind a transfer that holds the organization, then save, without a deadlock" do
    2.times do
      create(:non_employee_check, company: company, payable_to: "Island Supply", check_type: "vendor", payment_period_type: "none")
    end
    seeder_thread = nil
    ApplicationRecord.transaction do
      ApplicationRecord.connection.execute("SET LOCAL lock_timeout = '5s'")
      OrganizationLock.acquire!(company.organization_id, mode: "FOR UPDATE")
      seeder_pid = Queue.new
      seeder_thread = Thread.new do
        ApplicationRecord.connection_pool.with_connection do |connection|
          seeder_pid << connection.raw_connection.backend_pid
          CheckPayees::Seeder.new(company: company).call(apply: true)
        end
      end
      seeder_thread.instance_variable_set(:@backend_pid, Timeout.timeout(10) { seeder_pid.pop })
      wait_until_blocked_by(ApplicationRecord.connection.raw_connection.backend_pid, seeder_thread)
      expect(seeder_thread).to be_alive

      Company.lock.find(company.id)
    end

    expect(Timeout.timeout(10) { seeder_thread.value }.except(:candidates)).to eq(created: [ "Island Supply" ], existing: [], invalid: [])
    expect(CheckPayee.where(company: company).pluck(:name)).to eq([ "Island Supply" ])
  ensure
    seeder_thread&.join(10)
  end

  it "refuses the second of two concurrent payee edits with 409 and returns the first edit's saved payee" do
    payee = CheckPayee.create!(company: company, name: "Harbor Vendor", default_check_type: "vendor",
      created_by_user: first_user, updated_by_user: first_user)

    response = request_while_company_locked(:patch, "/api/v1/admin/check_payees/#{payee.id}",
      check_payee: { name: "Harbor Vendor (Second)", default_check_type: "other", lock_version: payee.lock_version }) do
      payee.update!(name: "Harbor Vendor (First)", default_check_type: "grt", updated_by_user: first_user)
    end

    expect(response).to have_http_status(:conflict), response.body
    expect(response.parsed_body).to include("code" => "stale_object")
    expect(response.parsed_body["check_payee"]).to include(
      "id" => payee.id,
      "name" => "Harbor Vendor (First)",
      "default_check_type" => "grt",
      "lock_version" => 1
    )
    expect(payee.reload).to have_attributes(name: "Harbor Vendor (First)", default_check_type: "grt", lock_version: 1)
    expect(AuditLog.where(company: company, action: "check_payees.updated", record_id: payee.id)).to be_empty
  end

  it "refuses the second of two concurrent template edits with 409 and returns the first edit's saved template" do
    payee = CheckPayee.create!(company: company, name: "Treasurer of Guam", default_check_type: "grt",
      created_by_user: first_user, updated_by_user: first_user)
    template = CheckPaymentTemplate.create!(company: company, check_payee: payee, name: "GRT monthly",
      check_type: "grt", payment_period_type: "month", memo_pattern: "{Month} {Year} GRT",
      default_description: "Gross receipts tax", created_by_user: first_user, updated_by_user: first_user)

    response = request_while_company_locked(:patch, "/api/v1/admin/check_payment_templates/#{template.id}",
      check_payment_template: { name: "GRT monthly (Second)", memo_pattern: "Second {Month} {Year}",
        lock_version: template.lock_version }) do
      template.update!(name: "GRT monthly (First)", memo_pattern: "First {Month} {Year}", updated_by_user: first_user)
    end

    expect(response).to have_http_status(:conflict), response.body
    expect(response.parsed_body).to include("code" => "stale_object")
    expect(response.parsed_body["check_payment_template"]).to include(
      "id" => template.id,
      "name" => "GRT monthly (First)",
      "memo_pattern" => "First {Month} {Year}",
      "lock_version" => 1
    )
    expect(template.reload).to have_attributes(name: "GRT monthly (First)", memo_pattern: "First {Month} {Year}", lock_version: 1)
    expect(AuditLog.where(company: company, action: "check_payment_templates.updated", record_id: template.id)).to be_empty
  end

  # Runs the request on its own connection while this connection holds the
  # company lock, waits until the request is blocked on it, runs the block
  # (the other user's write) and commits, then returns the request's response.
  def request_while_company_locked(verb, path, params)
    request_thread = nil
    ApplicationRecord.transaction do
      Company.lock.find(company.id)
      request_thread = start_request(verb, path, params)
      wait_until_blocked_by(ApplicationRecord.connection.raw_connection.backend_pid, request_thread)
      expect(request_thread).to be_alive
      yield
    end
    Timeout.timeout(10) { request_thread.value }[:response]
  ensure
    request_thread&.join(10)
  end

  def start_request(verb, path, params)
    started = Queue.new
    thread = Thread.new do
      ApplicationRecord.connection_pool.with_connection do |connection|
        started << connection.raw_connection.backend_pid
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.public_send(verb, path, params: params, as: :json)
        { response: session.response }
      end
    end
    thread.instance_variable_set(:@backend_pid, Timeout.timeout(10) { started.pop })
    thread
  end

  def wait_until_blocked_by(holder_pid, thread)
    waiter_pid = thread.instance_variable_get(:@backend_pid)
    Timeout.timeout(10) do
      until !thread.alive? || ApplicationRecord.connection_pool.with_connection { |connection|
        connection.select_value("SELECT #{Integer(holder_pid)} = ANY(pg_blocking_pids(#{Integer(waiter_pid)}))")
      }
        sleep 0.01
      end
    end
  end
end
