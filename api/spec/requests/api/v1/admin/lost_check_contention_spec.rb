# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Two operators replacing the same check", :postgres_concurrency, :detached_check_corrections, type: :request do
  self.use_transactional_tests = false

  prepend_before { @floor = committed_floor }
  after { purge_committed_rows!(@floor) }

  it "waits for the first writer and refuses the second operator's old number" do
    ensure_verified_test_tax_years(2026)
    company = create(:company, next_check_number: 4100)
    first = create(:user, company:, organization: company.organization, role: "admin")
    second = create(:user, company:, organization: company.organization, role: "admin")
    period = create(:pay_period, :committed, company:,
      start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 19))
    item = create(:payroll_item, :with_check, pay_period: period, employee: create(:employee, company:), check_number: "4000")
    locked = Queue.new
    release = Queue.new
    backends = Queue.new
    threads = []

    allow_any_instance_of(ApplicationController).to receive(:current_user) { Thread.current[:lost_check_actor] }
    allow(CheckActionReview).to receive(:verify!).and_wrap_original do |original, *args|
      original.call(*args)
      if Thread.current[:lost_check_actor] == first
        locked << true
        release.pop(timeout: 15) || raise("First check replacement was not released")
      end
    end
    submit = lambda do |actor|
      Thread.new do
        Thread.current[:lost_check_actor] = actor
        ApplicationRecord.connection_pool.with_connection do |connection|
          backends << connection.raw_connection.backend_pid
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.post("/api/v1/admin/payroll_items/#{item.id}/reprint",
            params: { expected_check_number: "4000", purpose: "lost_check", bank_stop_payment: "requested" },
            headers: { "X-Company-Id" => company.id.to_s }, as: :json)
          session.response
        end
      end
    end

    begin
      threads << submit.call(first)
      holder_pid = backends.pop(timeout: 10) || raise("First operator could not connect")
      locked.pop(timeout: 10) || raise("First operator did not reach the locked check")
      threads << submit.call(second)
      waiter_pid = backends.pop(timeout: 10) || raise("Second operator could not connect")
      Timeout.timeout(10) do
        until ApplicationRecord.connection.select_value("SELECT #{Integer(holder_pid)} = ANY(pg_blocking_pids(#{Integer(waiter_pid)}))")
          sleep 0.01
        end
      end
    ensure
      release << true
      threads.each { |thread| thread.join(15) || thread.kill.join(5) }
    end

    accepted, refused = threads.map(&:value)
    expect(accepted).to have_http_status(:created), accepted.body
    expect(refused).to have_http_status(:unprocessable_entity), refused.body
    expect(refused.parsed_body["error"]).to eq("This check was already replaced by #4100")
    expect(item.reload.check_number).to eq("4100")
    expect(item.check_events.where(event_type: "reprinted").count).to eq(1)
    expect(company.reload.next_check_number).to eq(4101)
  end
end
