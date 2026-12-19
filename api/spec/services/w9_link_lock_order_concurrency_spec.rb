# frozen_string_literal: true

require "rails_helper"
require "timeout"

# #1420, on real connections: every public W-9 link action, the sender's
# actions and worker edits take company, then employee, then invite. Whoever
# reaches the employee second sees what the first committed, nothing deadlocks,
# and mail goes out only once the locks are released.
RSpec.describe "W-9 link lock order", :postgres_concurrency do
  self.use_transactional_tests = false

  include W9SpecHelpers

  let(:pool) { ActiveRecord::Base.connection_pool }
  let(:codes) { Queue.new }

  before do
    stub_w9_fingerprint_key!
    allow(W9Notifications::InviteEmail).to receive(:deliver_invite).and_return(:captured)
    allow(W9Notifications::InviteEmail).to receive(:deliver_otp) { |code:, **| codes << code; :captured }
    @workers = []
    @ceremony_ids = W9CeremonyVersion.ids
    create_approved_w9_ceremony!
    @company = create(:company, name: "Lock Sample #{SecureRandom.hex(4)}")
    @admin = create(:user, role: :org_admin, company: @company, organization: @company.organization)
    scoped do
      enable_w9_digital!(@company, @admin)
      enable_signed_form_uploads!(@company, @admin)
      @contractor = create(:employee, company: @company, employment_type: "contractor", contractor_type: "individual",
        department: create(:department, company: @company), first_name: "Jordan", last_name: "Synthetic", email: "jordan-#{SecureRandom.hex(4)}@example.test",
        ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
      @invite = new_invite!
    end
  end

  after do
    @workers.each { |thread| thread.join(15) || raise("A worker is still running") }
    ApplicationRecord.transaction do
      connection = ApplicationRecord.connection
      connection.execute("SET LOCAL session_replication_role = replica")
      tables = connection.select_values(<<~SQL)
        SELECT c.table_name FROM information_schema.columns c
        JOIN information_schema.tables t USING (table_schema, table_name)
        WHERE c.table_schema = 'public' AND c.column_name = 'company_id' AND t.table_type = 'BASE TABLE'
      SQL
      tables.each { |table| connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE company_id = #{@company.id}") }
      W9CeremonyVersion.where.not(id: @ceremony_ids).delete_all
      Company.where(id: @company.id).delete_all
      Organization.where(id: @company.organization_id).delete_all
    end
  end

  def scoped(&) = TenantScope.with_company(@company.id, &)

  def new_invite!
    W9InviteService.create!(company: @company, employee: @contractor, actor: @admin,
      recipient_email: @contractor.email, email_binding_confirmed: true).invite
  end

  # Runs the block on its own connection; its value is the block's, or the error.
  def worker(pids: nil)
    thread = Thread.new do
      pool.with_connection do |connection|
        connection.execute("SET lock_timeout = '10s'")
        pids << connection.select_value("SELECT pg_backend_pid()") if pids
        scoped { yield }
      rescue StandardError => error
        error
      ensure
        connection.execute("RESET lock_timeout")
      end
    end
    @workers << thread
    thread
  end

  # Holds the company and employee the way an edit does, until `release`.
  def holding_employee(release)
    held = Queue.new
    thread = worker do
      Employee.transaction do
        Company.lock.find(@company.id)
        Employee.lock.find(@contractor.id)
        yield
        held << true
        Timeout.timeout(15) { release.pop }
      end
    end
    Timeout.timeout(10) { held.pop }
    thread
  end

  def wait_until_blocked(pids)
    pid = Timeout.timeout(10) { pids.pop }
    Timeout.timeout(10) do
      sleep 0.02 until pool.with_connection do |connection|
        connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
      end == "Lock"
    end
  end

  def value(thread) = Timeout.timeout(20) { thread.value }

  def find(record) = record.class.find(record.id)

  def verified_sign_args
    verify_w9_code!(@invite, send_w9_code!(@invite))
    args = { company: @company, employee: find(@contractor), invite: find(@invite),
      entries: synthetic_w9_entries("tin" => W9SpecHelpers::SYNTHETIC_SSN), auth_method: "invite_email_otp",
      session_ref_sha256: @invite.reload.otp_session_digest, ip_address: "127.0.0.1", user_agent: "RSpec" }
    preview = W9SigningService.new(**args).preview!
    args.merge(payload_sha256: preview[:payload_sha256], preview_token: preview[:preview_token],
      ceremony_version_id: preview[:ceremony][:id], typed_name: "Jordan Synthetic")
  end

  it "sends no code when the address changes while Send code waits, even if callbacks were skipped" do
    digest = scoped { open_w9_link!(@invite) }
    release = Queue.new
    pids = Queue.new
    edit = holding_employee(release) { Employee.where(id: @contractor.id).update_all(email: "moved@example.test") }
    send_code = worker(pids: pids) { W9InviteService.send_otp!(invite: find(@invite), exchange_digest: digest) }
    wait_until_blocked(pids)
    release << true

    value(edit)
    expect(value(send_code)).to be_a(W9InviteService::Unavailable)
    expect(codes).to be_empty
    expect(scoped { @invite.reload }).to have_attributes(status: "revoked", revoke_reason: "email_changed")
  end

  # Slice 1b: the edit itself closes the link, through W9Routes, as the person who made it.
  it "closes the link in the edit when the address changes while Send code waits" do
    digest = scoped { open_w9_link!(@invite) }
    release = Queue.new
    pids = Queue.new
    edit = holding_employee(release) do
      Current.set(user: @admin) { Employee.find(@contractor.id).update!(email: "moved@example.test") }
    end
    expect(scoped { find(@invite) }).to have_attributes(status: "pending")
    send_code = worker(pids: pids) { W9InviteService.send_otp!(invite: find(@invite), exchange_digest: digest) }
    wait_until_blocked(pids)
    release << true

    expect(value(edit)).not_to be_a(StandardError)
    expect(value(send_code)).to be_a(W9InviteService::Unavailable)
    expect(codes).to be_empty
    expect(scoped { @invite.reload }).to have_attributes(status: "revoked", revoke_reason: "email_changed", revoked_by_id: @admin.id)
    expect(scoped { AuditLog.where(action: "employee_w9#invites_revoked_after_email_change", record_id: @contractor.id).count }).to eq(1)
  end

  it "lets a reissue that waited behind an email edit send the new link to the new address" do
    release = Queue.new
    pids = Queue.new
    edit = holding_employee(release) do
      Current.set(user: @admin) { Employee.find(@contractor.id).update!(email: "moved@example.test") }
    end
    reissue = worker(pids: pids) do
      W9InviteService.create!(company: @company, employee: find(@contractor), actor: @admin,
        recipient_email: "moved@example.test", email_binding_confirmed: true).invite
    end
    wait_until_blocked(pids)
    release << true

    expect(value(edit)).not_to be_a(StandardError)
    fresh = value(reissue)
    expect(fresh).to be_a(EmployeeW9Invite)
    invites = scoped { EmployeeW9Invite.where(employee_id: @contractor.id).order(:id).pluck(:id, :status, :revoke_reason, :recipient_email) }
    expect(invites).to eq([ [ @invite.id, "revoked", "email_changed", @invite.recipient_email ],
                            [ fresh.id, "pending", nil, "moved@example.test" ] ])
  end

  it "refuses a signature that waited behind a paper W-9, and keeps only the paper" do
    args = scoped { verified_sign_args }
    release = Queue.new
    pids = Queue.new
    paper = holding_employee(release) do
      W9PaperUploadService.new(company: @company, employee: find(@contractor), actor: @admin, file: synthetic_pdf_upload,
        received_on: Date.current, legibility_confirmed: true).call!
    end
    sign = worker(pids: pids) { W9SigningService.new(**args).call! }
    wait_until_blocked(pids)
    release << true

    value(paper)
    expect(value(sign)).to be_a(W9InviteService::Unavailable)
    expect(scoped { EmployeeW9Submission.where(employee_id: @contractor.id).pluck(:source) }).to eq([ "paper_upload" ])
    expect(scoped { @invite.reload }).to have_attributes(status: "revoked", revoke_reason: "paper_received")
  end

  it "refuses an action on the old link that waited behind a reissue" do
    digest = scoped { open_w9_link!(@invite) }
    release = Queue.new
    pids = Queue.new
    reissue = holding_employee(release) { new_invite! }
    report = worker(pids: pids) { W9InviteService.report_misdirected!(invite: find(@invite), exchange_digest: digest) }
    wait_until_blocked(pids)
    release << true

    value(reissue)
    expect(value(report)).to be_a(W9InviteService::Unavailable)
    scoped do
      expect(@invite.reload.revoke_reason).to eq("reissued")
      expect(EmployeeW9Invite.where(employee_id: @contractor.id, status: "pending").count).to eq(1)
    end
  end

  it "accepts one of two signatures, one of two codes, and one of two sends made at once" do
    digest = scoped { open_w9_link!(@invite) }
    sends = Array.new(2) { worker { W9InviteService.send_otp!(invite: find(@invite), exchange_digest: digest) } }.map { |thread| value(thread) }
    expect(sends.grep(String).size).to eq(1)
    expect(sends.grep(W9InviteService::LockedOut).size).to eq(1)

    code = sends.grep(String).first
    checks = Array.new(2) { worker { W9InviteService.verify_otp!(invite: find(@invite), exchange_digest: digest, code: code) } }
      .map { |thread| value(thread) }
    expect(checks.grep(W9InviteService::OtpVerifyResult).size).to eq(1)
    expect(checks.grep(W9InviteService::Unavailable).size).to eq(1)

    scoped { @invite.reload.update!(otp_sent_at: 2.minutes.ago) }
    args = scoped { verified_sign_args }
    signatures = Array.new(2) { worker { W9SigningService.new(**args, employee: find(@contractor), invite: find(@invite)).call! } }
      .map { |thread| value(thread) }
    expect(signatures.grep(StandardError).map(&:class)).to eq([ W9InviteService::Unavailable ])
    expect(scoped { EmployeeW9Submission.where(employee_id: @contractor.id).count }).to eq(1)
  end

  it "holds no lock while a code is mailed" do
    digest = scoped { open_w9_link!(@invite) }
    locked = nil
    allow(W9Notifications::InviteEmail).to receive(:deliver_otp) do
      locked = value(worker do
        Employee.transaction do
          Company.lock("FOR UPDATE NOWAIT").find(@company.id)
          Employee.lock("FOR UPDATE NOWAIT").find(@contractor.id)
          EmployeeW9Invite.lock("FOR UPDATE NOWAIT").find(@invite.id).status
        end
      end)
    end
    scoped { W9InviteService.send_otp!(invite: @invite, exchange_digest: digest) }
    expect(locked).to eq("pending")
  end

  it "fails at once, instead of waiting, when close_others! is called without the employee lock" do
    release = Queue.new
    holder = holding_employee(release) { nil }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    outside = value(worker { Employee.transaction { W9Routes.close_others!(employee: find(@contractor), reason: "cancelled") } })
    no_transaction = value(worker { W9Routes.close_others!(employee: find(@contractor), reason: "cancelled") })
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    release << true
    value(holder)

    expect([ outside, no_transaction ]).to all(be_a(W9Routes::EmployeeNotLocked))
    expect(elapsed).to be < 5
    expect(scoped { @invite.reload.status }).to eq("pending")
  end

  it "accepts paper without waiting for an app link that is being ended" do
    link = scoped do
      EmployeeAccountLink.create!(company: @company, employee: @contractor, status: "active", w9_signing_preview: { "v" => 1 },
        user: create(:user, role: :portal_employee, company: @company, organization: @company.organization))
    end
    paper_done = Queue.new
    held = Queue.new
    # The order EmployeeLinks::Revoke uses: login, link, then a row naming the company.
    ending = worker do
      ApplicationRecord.transaction do
        EmployeeLinks::Close.lock_link_and_login!(find(link))
        held << true
        Timeout.timeout(15) { paper_done.pop }
        EmployeeLinks::Close.revoke!(find(link), reason: "Synthetic", actor: @admin)
      end
    end
    Timeout.timeout(10) { held.pop }
    paper = worker do
      W9PaperUploadService.new(company: @company, employee: find(@contractor), actor: @admin, file: synthetic_pdf_upload,
        received_on: Date.current, legibility_confirmed: true).call!
    end
    expect(value(paper).submission).to be_persisted
    paper_done << true
    expect(value(ending)).not_to be_a(StandardError)
    expect(scoped { @invite.reload.revoke_reason }).to eq("paper_received")
  end

  it "lets a bounce event and a reissue run together, with the bounce kept on the closed link" do
    scoped { @invite.update!(provider_message_id: "re_#{SecureRandom.hex(6)}", delivery_status: "sent", delivery_status_at: 1.minute.ago) }
    event_id = "msg_#{SecureRandom.hex(6)}"
    held = Queue.new
    release = Queue.new
    pids = Queue.new
    reissue = worker do
      Employee.transaction do
        Company.lock.find(@company.id)
        held << true
        Timeout.timeout(15) { release.pop }
        new_invite!
      end
    end
    Timeout.timeout(10) { held.pop }
    bounce = worker(pids: pids) do
      EmployeeDocuments::NoticeDeliveryEvent.record!(event_id: event_id, event_type: "email.bounced",
        message_id: @invite.provider_message_id, status: "bounced", bounce_type: "Permanent")
    end
    wait_until_blocked(pids)
    release << true

    expect(value(reissue)).to be_a(EmployeeW9Invite)
    expect(value(bounce)).to be_a(EmailProviderEvent)
    expect(scoped { @invite.reload }).to have_attributes(status: "revoked", revoke_reason: "reissued", delivery_status: "bounced")
  ensure
    EmailProviderEvent.where(event_id: event_id).delete_all
  end

  it "never deadlocks when links, reissues, paper and edits run together" do
    results = Queue.new
    jobs = [
      -> { open_w9_link!(find(@invite)) },
      -> { send_w9_code!(EmployeeW9Invite.where(employee_id: @contractor.id).order(:id).last) },
      -> { W9InviteService.report_misdirected!(invite: find(@invite), exchange_digest: open_w9_link!(find(@invite))) },
      -> { new_invite! },
      -> do
        W9PaperUploadService.new(company: @company, employee: find(@contractor), actor: @admin, received_on: Date.current,
          file: synthetic_pdf_upload(content: "%PDF-1.4\n% #{SecureRandom.hex}\n%%EOF\n"), legibility_confirmed: true).call!
      end,
      -> { Employee.transaction { Company.lock.find(@company.id) && Employee.lock.find(@contractor.id).update!(address_line1: SecureRandom.hex(3)) } },
      -> { Employee.transaction { Company.lock.find(@company.id) && Employee.lock.find(@contractor.id).update!(email: "e#{SecureRandom.hex(3)}@example.test") } }
    ]
    15.times do
      start = Queue.new
      threads = jobs.map { |job| worker { start.pop && instance_exec(&job) } }
      jobs.size.times { start << true }
      threads.each { |thread| results << value(thread) }
    end
    errors = Array.new(results.size) { results.pop }.grep(StandardError)
    expect(errors.grep_v(W9InviteService::Error)).to be_empty
    expect(scoped { EmployeeW9Invite.where(employee_id: @contractor.id, status: "pending").count }).to be <= 1
  end
end
