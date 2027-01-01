# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Tax return approval locking", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ApplicationRecord.connection_pool }

  before do
    @threads = []
    @organization = create(:organization)
    @reviewer = create(:user, organization: @organization, company: nil, role: :tax_only)
    @admin = create(:user, organization: @organization, company: nil, role: :tax_only)
    TenantScope.as_system(reason: "Set up Tax approval concurrency spec") do
      [ @reviewer, @admin ].each do |actor|
        TaxStaffAccessGrant.create!(organization: @organization, user: actor, tax_role: "admin", status: "active", granted_at: Time.current)
      end
    end
    @tax_return = TenantScope.with_tax_staff(@organization.id) do
      client = TaxClient.create!(organization: @organization, first_name: "Concurrency", last_name: "Sample")
      review = TaxWorkflowStage.seed_defaults!(@organization).find { |stage| stage.platform_default_key == "in_review" }
      TaxReturn.create!(organization: @organization, tax_client: client, tax_year: 2026, stage: review)
    end
  end

  after do
    @threads.each { |thread| Timeout.timeout(15) { thread.join } }
    ApplicationRecord.transaction do
      connection = ApplicationRecord.connection
      connection.execute("SET LOCAL session_replication_role = replica")
      %w[tax_return_workflow_events tax_returns tax_workflow_stages tax_clients tax_practice_settings tax_staff_access_grants finance_books users].each do |table|
        connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE organization_id = #{@organization.id}")
      end
      Organization.where(id: @organization.id).delete_all
    end
  end

  def worker(&)
    Thread.new do
      pool.with_connection do |connection|
        TenantScope.with_tax_staff(@organization.id) do
          ApplicationRecord.transaction do
            connection.execute("SET LOCAL lock_timeout = '8s'")
            yield connection
          end
        end
      end
      :saved
    rescue TaxReturns::Review::Refusal => error
      error.code
    end.tap { |thread| @threads << thread }
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def wait_for_lock(pid)
    Timeout.timeout(10) do
      loop do
        state = pool.with_connection do |connection|
          connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
        end
        return if state == "Lock"

        sleep 0.02
      end
    end
  end

  def approve_return(actor)
    record = TaxReturn.lock.find(@tax_return.id)
    TaxReturns::Review.new(record, actor: actor, admin: true)
      .approve!(version: @tax_return.tax_review_version, reason: "The other reviewer is away", move_to_next_stage: true)
  end

  def approval_count
    TenantScope.with_tax_staff(@organization.id) do
      TaxReturnWorkflowEvent.where(tax_return_id: @tax_return.id, event_type: "approved").count
    end
  end

  it "commits one approval when two Tax admins approve the same return" do
    holding = Queue.new
    release = Queue.new
    pid = Queue.new
    first = worker do
      approve_return(@reviewer)
      holding << true
      pop(release)
    end
    pop(holding)
    second = worker do |connection|
      pid << connection.select_value("SELECT pg_backend_pid()")
      approve_return(@admin)
    end
    wait_for_lock(pop(pid))
    release << true

    expect(first.value).to eq(:saved)
    expect(second.value).to eq("tax_review_already_approved")
    expect(approval_count).to eq(1)
  end

  it "uses the policy committed by a settings change that was holding its lock when approval began" do
    holding = Queue.new
    release = Queue.new
    pid = Queue.new
    change = worker do
      settings = TaxPracticeSetting.lock_for!(@organization)
      settings.update!(self_approval_policy: "nobody")
      holding << true
      pop(release)
    end
    pop(holding)
    approving = worker do |connection|
      pid << connection.select_value("SELECT pg_backend_pid()")
      approve_return(@admin)
    end
    wait_for_lock(pop(pid))
    release << true

    expect(change.value).to eq(:saved)
    expect(approving.value).to eq("tax_review_self_approval_denied")
    expect(approval_count).to eq(0)
  end
end
