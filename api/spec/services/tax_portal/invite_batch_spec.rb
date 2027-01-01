# frozen_string_literal: true

require "rails_helper"

# Portal invites at scale: a Tax admin invites many clients at once; the job
# invites each in the background, paced, with one result and one audit entry
# per client. Never two live invitations for a client, never sent twice.
RSpec.describe TaxPortal::InviteBatch, :rls do
  include TaxPracticeRequestHelpers

  let(:portal_domain) { "portal-batch.example.test" }
  let(:organization) { create(:organization, portal_host_label: "batch-firm") }
  let(:tax_admin) { create(:user, organization: organization, company: nil, role: :tax_only) }
  let(:sent) { [] }
  let(:sleeps) { [] }
  let(:sleeper) { ->(seconds) { sleeps << seconds } }

  around do |example|
    previous = %w[TAX_PORTAL_BASE_DOMAIN TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS].to_h { |key| [ key, ENV.fetch(key, nil) ] }
    ENV["TAX_PORTAL_BASE_DOMAIN"] = portal_domain
    TaxPortalOriginRegistry.invalidate!
    example.run
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    TaxPortalOriginRegistry.invalidate!
  end

  before do
    ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = organization.id.to_s
    RlsDatabase.reset_isolated_runtime_cache!
    allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
    allow(StagingMailTransport).to receive(:deliver) do |payload, **|
      sent << payload
      { "id" => "msg_#{sent.size}" }
    end
    tax_grant!(tax_admin, organization, tax_role: "admin")
    TenantScope.as_system(reason: "Spec client portal switch") do
      OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY,
        turned_on_at: Time.current)
    end
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def client!(last_name, email: "#{last_name.downcase}.client@example.test", **attributes)
    as_tax_staff(organization) do
      TaxClient.create!(organization: organization, first_name: "Sample", last_name: last_name, email: email, **attributes)
    end
  end

  def link!(client, **attributes)
    as_tax_staff(organization) do
      TaxClientAccountLink.create!(organization: organization, tax_client: client, relationship: "self",
        authorization_basis: "self", invited_email: client.email, **attributes)
    end
  end

  def staged_legacy!(client)
    TenantScope.as_tax_system(reason: "Stage a legacy portal login", actor: "spec", organization_id: organization.id) do
      TaxClientAccountLink.create!(organization: organization, tax_client: client, relationship: "self", authorization_basis: "self",
        status: "invited", invited_email: client.email, legacy_portal_login: true)
    end
  end

  def links_for(client)
    as_tax_staff(organization) { TaxClientAccountLink.for_organization(organization).where(tax_client_id: client.id).order(:id).to_a }
  end

  def start!(**options)
    as_tax_staff(organization) do
      described_class.start!(organization: organization, actor: tax_admin, request_key: options.delete(:key) || SecureRandom.hex(8),
        **options)
    end
  end

  def run!(batch)
    as_tax_staff(organization) do
      record = described_class.find(organization, batch.id)
      loop { break unless record.process_slice!(sleeper: sleeper) }
      described_class.find(organization, batch.id)
    end
  end

  it "invites a selection: sends the new and the carried-over wording, and skips who it shouldn't" do
    fresh = client!("Fresh")
    legacy = client!("Legacy")
    staged = staged_legacy!(legacy)
    no_email = client!("Noemail", email: nil)
    joined = client!("Joined")
    link!(joined, status: "active", user: create(:user, organization: organization, company: nil, role: :tax_client),
      accepted_at: 1.day.ago)
    pending = client!("Pending")
    waiting = link!(pending, status: "invited", invite_token_digest: "c" * 64, invite_expires_at: 3.days.from_now,
      last_invited_at: 1.day.ago)
    archived = client!("Archived")
    as_tax_staff(organization) { archived.archive!(tax_admin) }

    ids = [ fresh, legacy, no_email, joined, pending, archived ].map(&:id) + [ 999_999_999 ]
    preview = as_tax_staff(organization) { described_class.preview(organization: organization, client_ids: ids) }
    expect(preview).to include(total: 7, ready: 2, no_email: 1, has_access: 1, invite_pending: 1, archived: 1, not_found: 1)

    batch, replayed = start!(client_ids: ids)
    expect(replayed).to be(false)
    expect(TaxPortalInviteBatchJob).to have_been_enqueued.with(organization.id, batch.id)

    finished = run!(batch)
    summary = finished.summary
    expect(summary).to include(state: "finished", total: 7, done: 7, sent: 2, skipped: 5, failed: 0)
    expect(summary[:reasons]).to eq("archived" => 1, "has_access" => 1, "invite_pending" => 1, "no_email" => 1, "not_found" => 1)
    expect(finished.results.fetch(fresh.id.to_s)).to include("outcome" => "sent", "template" => "new")
    expect(finished.results.fetch(legacy.id.to_s)).to include("outcome" => "sent", "template" => "carried_over")

    expect(sent.map { |payload| payload[:to] }).to contain_exactly(fresh.email, legacy.email)
    new_mail = sent.find { |payload| payload[:to] == fresh.email }
    moved_mail = sent.find { |payload| payload[:to] == legacy.email }
    expect(new_mail[:text]).to include("has set up a secure client portal for you", "https://batch-firm.portal.#{portal_domain}/invite#token=")
    expect(moved_mail[:text]).to include("has moved to a new secure client portal", "old portal password doesn't carry over")
    # Returns aren't signed there, so neither says they are.
    expect(new_mail[:text]).to include("You can follow your returns, see what we need from you and send papers from your phone or computer.")
    expect(moved_mail[:text]).to include("You can follow your returns, see what we need from you and send papers there.")
    expect(sent.map { |payload| "#{payload[:text]} #{payload[:html]}" }).to all(satisfy { |mail| mail !~ /sign forms/i })

    # The staged legacy link was converted in place, keeping its mark.
    expect(links_for(legacy).map(&:id)).to eq([ staged.id ])
    expect(links_for(legacy).sole).to have_attributes(status: "invited", legacy_portal_login: true, invited_by_id: tax_admin.id)
    expect(links_for(legacy).sole.last_invited_at).to be_within(1.minute).of(Time.current)
    expect(links_for(pending).sole.invite_token_digest).to eq(waiting.invite_token_digest)

    entries = tax_audit_entries.select { |entry| entry.action.start_with?("tax_portal_invite_batch#") }
    expect(entries.map(&:action).tally).to eq("tax_portal_invite_batch#queued" => 1, "tax_portal_invite_batch#result" => 7,
      "tax_portal_invite_batch#finished" => 1)
    expect(entries.map { |entry| entry.metadata.to_json }.join).not_to include("@example.test")
    expect(finished.summary.to_json + finished.results.to_json).not_to include("@example.test")
  end

  it "replaces an expired invitation in place and never leaves two live ones" do
    client = client!("Expired")
    old = link!(client, status: "invited", invite_token_digest: "d" * 64, invite_expires_at: 1.day.ago)
    stale = link!(client, status: "invited", invite_token_digest: "e" * 64, invite_expires_at: 2.days.ago,
      invited_email: "older.address@example.test")

    batch, = start!(client_ids: [ client.id ])
    run!(batch)

    links = links_for(client)
    expect(links.map(&:id)).to eq([ old.id, stale.id ])
    expect(links.first).to have_attributes(status: "invited", invited_email: client.email)
    expect(links.first.invite_token_digest).not_to eq("d" * 64)
    expect(links.first.invite_expires_at).to be > Time.current
    expect(links.last).to have_attributes(status: "revoked", revocation_reason: "Replaced by a new invitation")
    expect(sent.size).to eq(1)
  end

  it "with resend_pending replaces a waiting invitation rather than skipping it" do
    client = client!("Resend")
    waiting = link!(client, status: "invited", invite_token_digest: "f" * 64, invite_expires_at: 5.days.from_now)

    batch, = start!(client_ids: [ client.id ], resend_pending: true)
    finished = run!(batch)

    expect(finished.results.fetch(client.id.to_s)["outcome"]).to eq("sent")
    expect(links_for(client).map(&:id)).to eq([ waiting.id ])
    expect(links_for(client).sole.invite_token_digest).not_to eq("f" * 64)
  end

  it "returns the same batch for a repeated request key and refuses a second batch while one runs" do
    client = client!("Once")
    batch, = start!(client_ids: [ client.id ], key: "same-key-123")
    again, replayed = start!(client_ids: [ client.id ], key: "same-key-123")
    expect(replayed).to be(true)
    expect(again.id).to eq(batch.id)

    expect { start!(client_ids: [ client.id ]) }.to raise_error(described_class::Refused) { |error| expect(error.code).to eq("already_running") }
    run!(batch)
    expect(sent.size).to eq(1)

    # Running the finished batch again sends nothing more.
    run!(batch)
    expect(sent.size).to eq(1)
  end

  it "invites everyone matching a filter who has an email and no portal access" do
    first = client!("Alpha")
    client!("Bravo", email: nil)
    joined = client!("Charlie")
    link!(joined, status: "active", user: create(:user, organization: organization, company: nil, role: :tax_client),
      accepted_at: 1.day.ago)
    business = client!("Delta", client_type: "business", business_name: "Delta Example LLC")

    batch, = start!(filter: { q: nil, client_type: "individual", portal_status: nil })
    expect(batch.batch.tax_client_ids).to eq([ first.id ])
    expect(batch.batch.tax_client_ids).not_to include(business.id)
    run!(batch)

    expect { start!(filter: { q: "nobody-matches", client_type: nil, portal_status: nil }) }
      .to raise_error(described_class::Refused) { |error| expect(error.code).to eq("nothing_to_send") }
  end

  it "paces sends and retries a rate-limited send before recording it" do
    clients = Array.new(2) { |index| client!("Paced#{index}") }
    calls = 0
    allow(StagingMailTransport).to receive(:deliver) do |payload, **|
      calls += 1
      raise Resend::Error::RateLimitExceededError.new("slow down", 429, {}) if calls == 1

      sent << payload
      { "id" => "msg_#{sent.size}" }
    end
    expect(TaxPortal::InvitePace).to receive(:wait_for_slot!).exactly(3).times.and_call_original

    batch, = start!(client_ids: clients.map(&:id))
    finished = run!(batch)

    expect(finished.summary).to include(sent: 2, failed: 0)
    expect(sleeps).to include(described_class::RATE_LIMIT_WAIT.to_f)
  end

  it "records a send that stays rate limited as failed, with the invitation kept for a resend" do
    client = client!("Limited")
    allow(StagingMailTransport).to receive(:deliver).and_raise(Resend::Error::RateLimitExceededError.new("slow down", 429, {}))

    batch, = start!(client_ids: [ client.id ])
    finished = run!(batch)

    expect(finished.results.fetch(client.id.to_s)).to include("outcome" => "failed", "reason" => "email_rate_limited")
    expect(links_for(client).sole.status).to eq("invited")
  end

  it "stops, naming every remaining client, once the starter loses Tax admin access" do
    clients = Array.new(2) { |index| client!("Stop#{index}") }
    batch, = start!(client_ids: clients.map(&:id))
    TenantScope.as_system(reason: "Spec revoke grant") do
      TaxStaffAccessGrant.where(user: tax_admin, organization: organization).update_all(tax_role: "employee")
    end

    finished = run!(batch)
    expect(finished.summary).to include(state: "stopped", failed: 2, stopped_reason: "starter_not_admin")
    expect(sent).to be_empty
  end

  it "stops partway with every client still waiting recorded as stopped, so the counts and the audit log add up" do
    clients = Array.new(25) { |index| client!(format("Many%02d", index)) }
    batch, = start!(client_ids: clients.map(&:id))
    as_tax_staff(organization) { expect(described_class.find(organization, batch.id).process_slice!(sleeper: sleeper)).to be(true) }
    expect(sent.size).to eq(described_class::SLICE_SIZE)

    TenantScope.as_system(reason: "Spec revoke grant") do
      TaxStaffAccessGrant.where(user: tax_admin, organization: organization).update_all(tax_role: "employee")
    end
    finished = run!(batch)

    expect(finished.summary).to include(state: "stopped", total: 25, done: 25, sent: 20, failed: 5, stopped_reason: "starter_not_admin")
    expect(finished.summary[:reasons]).to eq("stopped" => 5)
    results = tax_audit_entries.select { |entry| entry.action == described_class::RESULT }
    expect(results.size).to eq(25)
    expect(results.count { |entry| entry.metadata["reason"] == "stopped" }).to eq(5)
    expect(sent.size).to eq(20)
  end

  it "reads each client again just before inviting it: a changed email, an archive or a new joiner mid-run" do
    first = client!("Mid0")
    moved = client!("Mid1")
    archived = client!("Mid2")
    joined = client!("Mid3")
    allow(StagingMailTransport).to receive(:deliver) do |payload, **|
      if sent.empty?
        as_tax_staff(organization) do
          moved.update!(email: "fixed.address@example.test")
          archived.archive!(tax_admin)
        end
        link!(joined, relationship: "spouse", authorization_basis: "joint_return_spouse", status: "active",
          user: create(:user, organization: organization, company: nil, role: :tax_client), accepted_at: Time.current)
      end
      sent << payload
      { "id" => "msg_#{sent.size}" }
    end

    batch, = start!(client_ids: [ first, moved, archived, joined ].map(&:id))
    finished = run!(batch)

    expect(sent.map { |payload| payload[:to] }).to eq([ first.email, "fixed.address@example.test" ])
    expect(finished.results.fetch(archived.id.to_s)).to include("outcome" => "skipped", "reason" => "archived")
    expect(finished.results.fetch(joined.id.to_s)).to include("outcome" => "skipped", "reason" => "has_access")
    expect(links_for(moved).sole.invited_email).to eq("fixed.address@example.test")
  end

  it "never replaces or resends an invitation issued after the batch started (a restart, or a single invite meanwhile)" do
    restarted = client!("Restart")
    manual = client!("Manual")
    batch, = start!(client_ids: [ restarted.id, manual.id ], resend_pending: true)

    # The batch's own invitation, issued before its job stopped without
    # recording it, and a single invite staff sent while the batch waited.
    issued = [ restarted, manual ].map do |client|
      as_tax_staff(organization) do
        TaxPortal::StaffPortalAccessService.new(organization: organization, tax_client: client, actor: tax_admin)
          .invite({ relationship: "self", invited_email: client.email }, replace: :expired).link.invite_token_digest
      end
    end

    finished = run!(batch)
    expect(sent).to be_empty
    expect(finished.summary).to include(sent: 0, skipped: 2)
    expect(finished.summary[:reasons]).to eq("already_sent" => 2)
    expect([ restarted, manual ].map { |client| links_for(client).sole.invite_token_digest }).to eq(issued)
  end

  it "refuses a second live taxpayer invitation to another address, and the bulk run skips that client" do
    client = client!("Twice")
    waiting = link!(client, status: "invited", invite_token_digest: "a" * 64, invite_expires_at: 5.days.from_now,
      invited_email: "older.address@example.test", last_invited_at: 1.day.ago)

    refusal = as_tax_staff(organization) do
      TaxPortal::StaffPortalAccessService.new(organization: organization, tax_client: client, actor: tax_admin)
        .invite({ relationship: "self", invited_email: client.email }, replace: :expired)
    end
    expect(refusal).to be_a(TaxPortal::StaffPortalAccessService::Refusal)
    expect(refusal.code).to eq("portal_self_invite_pending")

    batch, = start!(client_ids: [ client.id ])
    finished = run!(batch)
    expect(finished.results.fetch(client.id.to_s)).to include("outcome" => "skipped", "reason" => "invite_pending")
    expect(links_for(client).map(&:id)).to eq([ waiting.id ])
    expect(sent).to be_empty
  end

  it "waits out the mail service's Retry-After, and gives up on one too long to wait" do
    client = client!("RetryAfter")
    calls = 0
    allow(StagingMailTransport).to receive(:deliver) do |payload, **|
      calls += 1
      raise Resend::Error::RateLimitExceededError.new("slow down", 429, { "retry-after" => "5" }) if calls == 1

      sent << payload
      { "id" => "msg_#{sent.size}" }
    end
    batch, = start!(client_ids: [ client.id ])
    expect(run!(batch).summary).to include(sent: 1)
    expect(sleeps).to include(5)

    later = client!("RetryLater")
    allow(StagingMailTransport).to receive(:deliver)
      .and_raise(Resend::Error::RateLimitExceededError.new("slow down", 429, { "retry-after" => "120" }))
    sleeps.clear
    second, = start!(client_ids: [ later.id ])
    expect(run!(second).results.fetch(later.id.to_s)).to include("outcome" => "failed", "reason" => "email_rate_limited")
    expect(sleeps).not_to include(120)
  end

  it "picks the moved-portal wording from the client's other links even outside a Tax scope" do
    client = client!("Wording")
    staged_legacy!(client)
    fresh = TenantScope.as_tax_system(reason: "Spec second link", actor: "spec", organization_id: organization.id) do
      TaxClientAccountLink.create!(organization: organization, tax_client: client, relationship: "self", authorization_basis: "self",
        status: "revoked", invited_email: client.email, revoked_at: Time.current, revocation_reason: "spec")
    end
    expect(RlsConfiguration.mode).to eq("raise")
    expect(fresh.legacy_portal_login).to be(false)
    # Strict (:rls): an unscoped Tax query raises.
    expect(TaxPortal::InviteEmail.template_for(fresh)).to eq("carried_over")
  end

  it "refuses to start while the firm's client email is held" do
    ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = ""
    expect { start!(client_ids: [ client!("Held").id ]) }
      .to raise_error(described_class::Refused) { |error| expect(error.code).to eq("email_held") }
  end

  it "emails a single invite from its sealed token, and not once the invitation has changed" do
    client = client!("Single")
    invitation = as_tax_staff(organization) do
      TaxPortal::StaffPortalAccessService.new(organization: organization, tax_client: client, actor: tax_admin)
        .invite({ relationship: "self", invited_email: client.email })
    end
    sealed = described_class.seal_token(invitation.link, invitation.raw_token)
    expect(sealed).not_to include(invitation.raw_token)

    single = as_tax_staff(organization) do
      described_class.start_single!(organization: organization, actor: tax_admin, link: invitation.link, raw_token: invitation.raw_token)
    end
    expect(TaxPortalInviteBatchJob).to have_been_enqueued.with(organization.id, single.id, kind_of(String))

    TaxPortalInviteBatchJob.perform_now(organization.id, single.id, sealed)
    expect(sent.sole[:to]).to eq(client.email)
    expect(sent.sole[:text]).to include("#token=#{invitation.raw_token}")
    expect(as_tax_staff(organization) { described_class.find(organization, single.id).summary }).to include(state: "finished", sent: 1)

    revoked = as_tax_staff(organization) do
      invitation.link.revoke!(actor: tax_admin)
      described_class.start_single!(organization: organization, actor: tax_admin, link: invitation.link, raw_token: invitation.raw_token)
    end
    TaxPortalInviteBatchJob.perform_now(organization.id, revoked.id, sealed)
    expect(sent.size).to eq(1)
    expect(as_tax_staff(organization) { described_class.find(organization, revoked.id).results.values.sole })
      .to include("outcome" => "failed", "reason" => "link_changed")
  end
end
