# frozen_string_literal: true

require "rails_helper"
require "timeout"

# A self invitation locks the client's waiting self links FOR UPDATE before
# its duplicate checks, and a redemption or revoke locks the link it changes.
# On two real connections, either order ends cleanly:
# - a redemption or revoke that holds the link first commits, then the
#   invitation is refused (the client joined) or issues a fresh link (the
#   old one was revoked); never a check violation;
# - an invitation that holds the link first makes a redemption wait, which
#   then finds the token replaced;
# - the bulk job records a client that joined under it as skipped, has_access.
RSpec.describe "Tax portal invitation and redemption locking", :postgres_concurrency do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  before do
    @workers = []
    @organization = create(:organization, portal_host_label: "lock-firm")
    @admin = create(:user, organization: @organization, company: nil, role: :tax_only)
    @joiner = create(:user, organization: @organization, company: nil, role: :tax_client)
    @client = TenantScope.with_tax_staff(@organization.id) do
      TaxClient.create!(organization: @organization, first_name: "Sample", last_name: "Lock", email: "lock.client@example.test")
    end
  end

  after do
    @workers.each do |thread|
      Timeout.timeout(10) { thread.join }
    rescue StandardError
      raise if thread.alive?
    end

    ApplicationRecord.transaction do
      connection = ApplicationRecord.connection
      connection.execute("SET LOCAL session_replication_role = replica")
      RlsTables::RLS_TAX_PROTECTED_TABLES.each do |table|
        connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE organization_id = #{@organization.id}")
      end
      connection.execute("DELETE FROM tax_staff_access_grants WHERE organization_id = #{@organization.id}")
      connection.execute("DELETE FROM organization_module_switches WHERE organization_id = #{@organization.id}")
      User.where(organization_id: @organization.id).delete_all
      FinanceBook.where(organization_id: @organization.id).delete_all
      Organization.where(id: @organization.id).delete_all
    end
  end

  def waiting_link!(expires_at: 5.days.from_now, digest: "a" * 64)
    TenantScope.with_tax_staff(@organization.id) do
      TaxClientAccountLink.create!(organization: @organization, tax_client: @client, relationship: "self", authorization_basis: "self",
        status: "invited", invited_email: @client.email, invite_token_digest: digest, invite_expires_at: expires_at,
        last_invited_at: 1.day.ago)
    end
  end

  def invite(replace:)
    TaxPortal::StaffPortalAccessService.new(organization: @organization, tax_client: @client, actor: @admin)
      .invite({ relationship: "self", invited_email: @client.email }, replace: replace)
  end

  # What a redemption does to the link it holds FOR UPDATE.
  def redeem!(link_id)
    TaxClientAccountLink.where(id: link_id).update_all(status: "active", user_id: @joiner.id, accepted_at: Time.current,
      invite_token_digest: nil, invite_expires_at: nil, updated_at: Time.current)
  end

  # Runs the block in its own connection, transaction and Tax staff scope;
  # the thread's value is the block's value, or the error it raised.
  def staff_worker
    thread = Thread.new do
      pool.with_connection do |connection|
        connection.execute("SET lock_timeout = '10s'")
        TenantScope.with_tax_staff(@organization.id) { ApplicationRecord.transaction { yield connection } }
      rescue StandardError => error
        error
      ensure
        connection.execute("RESET lock_timeout")
      end
    end
    @workers << thread
    thread
  end

  def pop(queue)
    Timeout.timeout(10) { queue.pop }
  end

  def wait_for_blocked(pid_queue)
    pid = pop(pid_queue)
    Timeout.timeout(10) do
      loop do
        waiting = pool.with_connection do |connection|
          connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
        end
        return if waiting == "Lock"

        sleep 0.02
      end
    end
  end

  def result(thread)
    Timeout.timeout(15) { thread.value }
  end

  def links
    TenantScope.with_tax_staff(@organization.id) { TaxClientAccountLink.where(tax_client_id: @client.id).order(:id).to_a }
  end

  # The first worker takes the link FOR UPDATE and holds it; the second
  # starts and blocks on it; then the first finishes.
  def holding_first(first_step, second_step)
    holding = Queue.new
    release = Queue.new
    second_pid = Queue.new
    first = staff_worker do |connection|
      value = first_step.call(connection)
      holding << true
      pop(release)
      value
    end
    pop(holding)
    second = staff_worker do |connection|
      second_pid << connection.select_value("SELECT pg_backend_pid()")
      second_step.call(connection)
    end
    wait_for_blocked(second_pid)
    release << true
    [ result(first), result(second) ]
  end

  it "refuses a resend cleanly once a redemption holding the link commits first" do
    waiting = waiting_link!
    redeemed, invitation = holding_first(
      lambda { |_|
        TaxClientAccountLink.lock("FOR UPDATE").find(waiting.id)
        redeem!(waiting.id)
      },
      ->(_) { invite(replace: :any) }
    )

    expect(redeemed).to eq(1)
    expect(invitation).to be_a(TaxPortal::StaffPortalAccessService::Refusal)
    expect(invitation.code).to eq("portal_self_link_exists")
    expect(links.map { |link| [ link.id, link.status ] }).to eq([ [ waiting.id, "active" ] ])
  end

  it "issues a fresh link once a revoke holding the expired one commits first" do
    expired = waiting_link!(expires_at: 1.day.ago, digest: "b" * 64)
    revoked, invitation = holding_first(
      lambda { |_|
        TaxClientAccountLink.lock("FOR UPDATE").find(expired.id).revoke!(actor: @admin, reason: "spec")
        :revoked
      },
      ->(_) { invite(replace: :expired) }
    )

    expect(revoked).to eq(:revoked)
    expect(invitation).to be_a(TaxPortal::StaffPortalAccessService::Invitation)
    expect(invitation.link.id).not_to eq(expired.id)
    expect(links.map(&:status)).to eq(%w[revoked invited])
  end

  it "makes a redemption wait for an invitation holding the link, which then finds the token replaced" do
    waiting = waiting_link!
    invitation, seen_digest = holding_first(
      ->(_) { invite(replace: :any) },
      ->(_) { TaxClientAccountLink.lock("FOR UPDATE").find(waiting.id).invite_token_digest }
    )

    expect(invitation).to be_a(TaxPortal::StaffPortalAccessService::Invitation)
    expect(invitation.link.id).to eq(waiting.id)
    expect(seen_digest).to eq(invitation.link.invite_token_digest)
    expect(seen_digest).not_to eq("a" * 64)
  end

  context "in a bulk resend" do
    around do |example|
      keys = %w[TAX_PORTAL_BASE_DOMAIN TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS]
      previous = ENV.to_h.slice(*keys)
      ENV["TAX_PORTAL_BASE_DOMAIN"] = "portal-lock.example.test"
      TaxPortalOriginRegistry.invalidate!
      example.run
    ensure
      keys.each { |key| previous.key?(key) ? ENV[key] = previous[key] : ENV.delete(key) }
      TaxPortalOriginRegistry.invalidate!
    end

    before do
      ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = @organization.id.to_s
      allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
      allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
      allow(StagingMailTransport).to receive(:deliver).and_return({ "id" => "msg_1" })
      TenantScope.as_system(reason: "Spec lock grants") do
        TaxStaffAccessGrant.create!(user: @admin, organization: @organization, tax_role: "admin", status: "active",
          granted_at: Time.current)
        OrganizationModuleSwitch.create!(organization: @organization, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
          turned_on_at: Time.current)
      end
    end

    it "records a client who joined under the job as skipped, has_access" do
      waiting = waiting_link!
      batch = TenantScope.with_tax_staff(@organization.id) do
        TaxPortalInviteBatch.create!(organization: @organization, kind: "bulk", request_key: "lock-#{SecureRandom.hex(6)}",
          started_by: @admin, tax_client_ids: [ @client.id ], resend_pending: true, started_at: 1.minute.ago)
      end
      _, more = holding_first(
        lambda { |_|
          TaxClientAccountLink.lock("FOR UPDATE").find(waiting.id)
          redeem!(waiting.id)
        },
        ->(_) { TaxPortal::InviteBatch.find(@organization, batch.id).process_slice!(sleeper: ->(_) { }) }
      )

      expect(more).to be(false)
      results = TenantScope.with_tax_staff(@organization.id) { TaxPortalInviteBatch.find(batch.id).results }
      expect(results.fetch(@client.id.to_s)).to include("outcome" => "skipped", "reason" => "has_access")
      expect(StagingMailTransport).not_to have_received(:deliver)
    end
  end
end
