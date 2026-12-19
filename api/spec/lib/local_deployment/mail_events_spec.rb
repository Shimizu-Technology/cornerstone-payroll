# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# The local production copy's mail decision log (M1.3): correlated message
# and recipient events in LOCAL_MAIL_CAPTURE_DIR/events.jsonl, attachment
# bytes with SHA-256, and nothing at all outside DEPLOYMENT_ENV=local.
RSpec.describe LocalDeployment::MailEvents do
  let(:dir) { Dir.mktmpdir }
  let(:organization) { create(:organization) }
  let(:demo) { create_live_demo_company(organization: organization, name: "Harbor Finch Kitchen", fixture_key: "harbor-finch-kitchen") }

  after { FileUtils.rm_rf(dir) }

  def with_env(values)
    old = ENV.to_h
    ENV.replace(old.except(*LocalDeployment::HOSTED_MARKERS).merge(values).compact)
    yield
  ensure
    ENV.replace(old)
  end

  def local(&) = with_env("DEPLOYMENT_ENV" => "local", "LOCAL_MAIL_CAPTURE_DIR" => dir, "DEMO_EMAIL_ALLOWLIST" => "listed@example.com", &)

  def events = File.exist?(File.join(dir, "events.jsonl")) ? File.readlines(File.join(dir, "events.jsonl")).map { |line| JSON.parse(line) } : []

  [ "production", "staging", nil, "development" ].each do |deployment|
    it "does nothing when DEPLOYMENT_ENV is #{deployment.inspect}" do
      with_env("DEPLOYMENT_ENV" => deployment, "LOCAL_MAIL_CAPTURE_DIR" => dir) do
        value = described_class.message(channel: "payroll_reminder", company: demo, upstream: [ "a@example.com" ]) do
          expect(described_class.current).to be_nil
          described_class.upstream!([ "a@example.com" ])
          described_class.record("captured", recipient: "a@example.com")
          :block_value
        end
        expect(value).to eq(:block_value)
      end
      expect(Dir.children(dir)).to be_empty
    end
  end

  [ "production", "staging", nil, "development", "test" ].each do |deployment|
    it "never evaluates a message's company or recipients, nor a refusal's details, when DEPLOYMENT_ENV is #{deployment.inspect}" do
      boom = -> { raise ActiveRecord::ConnectionTimeoutError }
      employee = instance_double(Employee)
      allow(employee).to receive(:email).and_raise(ActiveRecord::ConnectionTimeoutError)
      with_env("DEPLOYMENT_ENV" => deployment, "LOCAL_MAIL_CAPTURE_DIR" => dir, "DEMO_EMAIL_ALLOWLIST" => "listed@example.com") do
        expect(described_class.message(channel: "x", company: boom, upstream: boom) { :sent }).to eq(:sent)
        expect { EmployeeLinks::Invite.new(employee: employee, actor: nil, delivery: "email").send(:record_refusal, EmployeeLinks::Error.new("x")) }
          .not_to raise_error
        allow(described_class).to receive(:record)
        expect(DemoOutbound.filter(company: demo, emails: [ "unlisted@example.com" ], channel: "payroll_reminder")).to eq([])
        expect(described_class).not_to have_received(:record)
      end
      expect(Dir.children(dir)).to be_empty
    end
  end

  it "in a local copy, never raises into the sender: an unreadable context is left out, an unwritable log is skipped" do
    local do
      boom = -> { raise ActiveRecord::ConnectionTimeoutError }
      expect(described_class.message(channel: "x", company: boom, upstream: boom) { :sent }).to eq(:sent)
      FileUtils.chmod(0o500, dir)
      expect { described_class.record("captured", recipient: "a@example.com") }.not_to raise_error
    ensure
      FileUtils.chmod(0o700, dir)
    end
  end

  it "in a local copy, never lets a refusal's log replace the refusal the caller gets" do
    employee = create(:employee, company: demo, email: "unlisted@example.com")
    local do
      allow(described_class).to receive(:record).and_raise(RuntimeError, "log failed")
      expect(EmployeeLinks::Invite.new(employee: employee, actor: nil, delivery: "email").send(:record_refusal, EmployeeLinks::Error.new("x")))
        .to be_nil
    end
  end

  it "logs one decision per recipient and outcome in a message, however often the recipient is checked" do
    local do
      described_class.message(channel: "payroll_reminder", company: demo) do
        2.times { DemoOutbound.filter(company: demo, emails: [ "unlisted@example.com" ], channel: "payroll_reminder") }
        DemoOutbound.scoped(demo) { StagingMailTransport.deliver({ from: "p@example.com", to: [ "unlisted@example.com" ], subject: "x", html: "x" }) }
      end
    end
    expect(events.map { |event| event.values_at("recipient", "outcome") }).to eq([ [ "unlisted@example.com", "suppressed" ] ])
  end

  it "gives a transport call with no open message one message_id for its refusals, captures and capture file" do
    response = local do
      DemoOutbound.scoped(demo) do
        StagingMailTransport.deliver({ from: "p@example.com", to: [ "listed@example.com", "unlisted@example.com" ], subject: "x", html: "x" })
      end
    end
    expect(events.map { |event| event["message_id"] }.uniq).to eq([ response.fetch("message_id") ])
    expect(events.map { |event| event.values_at("recipient", "outcome") })
      .to contain_exactly([ "unlisted@example.com", "suppressed" ], [ "listed@example.com", "captured" ])
    expect(JSON.parse(File.read(File.join(dir, "#{response.fetch('id')}.json")))["message_id"]).to eq(response.fetch("message_id"))
  end

  it "correlates one message's upstream recipients, suppressions and captures, and tells a skip from a refusal" do
    local do
      described_class.message(channel: "payroll_reminder", company: demo, upstream: [ "Listed@example.com", "unlisted@example.com" ]) do
        kept = DemoOutbound.filter(company: demo, emails: [ "listed@example.com", "unlisted@example.com" ], channel: "payroll_reminder")
        expect(kept).to eq([ "listed@example.com" ])
        # A sender nested inside joins the open message.
        described_class.message(channel: "other", upstream: [ "ignored@example.com" ]) do
          DemoOutbound.scoped(demo) { StagingMailTransport.deliver({ from: "p@example.com", to: kept, subject: "Hi", html: "x" }) }
        end
      end
      described_class.message(channel: "employee_link_invite", company: demo) do
        described_class.record("skipped", recipient: "e@example.com", reason: "notifications_off")
      end
      described_class.record("refused", recipient: "e@example.com", reason: "demo_approval_required", channel: "employee_link_invite", company_id: demo.id)
    end

    first, *rest = events
    expect(first).to include("event" => "message", "channel" => "payroll_reminder", "company_id" => demo.id,
      "upstream_recipients" => [ "listed@example.com", "unlisted@example.com" ])
    message_id = first.fetch("message_id")
    recipients = rest.first(2)
    expect(recipients).to contain_exactly(
      include("message_id" => message_id, "recipient" => "unlisted@example.com", "outcome" => "suppressed", "reason" => "not_on_demo_list"),
      include("message_id" => message_id, "recipient" => "listed@example.com", "outcome" => "captured", "capture_id" => a_string_starting_with("local-"))
    )
    skip, refusal = rest.last(2)
    expect(skip).to include("outcome" => "skipped", "reason" => "notifications_off", "channel" => "employee_link_invite")
    expect(refusal).to include("outcome" => "refused", "reason" => "demo_approval_required")
    expect([ skip["message_id"], refusal["message_id"] ]).to all(start_with("msg-"))
    expect(skip["message_id"]).not_to eq(message_id)
    capture = JSON.parse(File.read(File.join(dir, "#{recipients.find { |row| row['outcome'] == 'captured' }['capture_id']}.json")))
    expect(capture["message_id"]).to eq(message_id)
    expect(described_class.current).to be_nil
  end

  it "logs an emailed invite refused to the caller as refused, with the refusal's reason" do
    employee = create(:employee, company: demo, email: "unlisted@example.com")
    invite = EmployeeLinks::Invite.new(employee: employee, actor: nil, delivery: "email")
    local do
      invite.send(:record_refusal, EmployeeLinks::Error.new(Company::DEMO_RECIPIENT_REFUSED_MESSAGE))
      invite.send(:record_refusal, EmployeeLinks::Error.new(DemoAccess::NOT_APPROVED_SENTENCE))
      EmployeeLinks::Invite.new(employee: employee, actor: nil, delivery: "code").send(:record_refusal, EmployeeLinks::Error.new("x"))
    end

    expect(events.map { |event| event.slice("outcome", "reason", "recipient", "channel") }).to eq([
      { "outcome" => "refused", "reason" => "demo_recipient_refused", "recipient" => "unlisted@example.com", "channel" => "employee_link_invite" },
      { "outcome" => "refused", "reason" => "demo_approval_required", "recipient" => "unlisted@example.com", "channel" => "employee_link_invite" }
    ])
  end

  it "keeps attachment bytes under attachments/<message_id>/ with their SHA-256" do
    pdf = "%PDF-1.4\n%\xE2\xE3\xCF\xD3\nfixture \xFF\x00\n%%EOF\n".b
    response = local do
      described_class.message(channel: "attachment_probe", company: demo) do
        StagingMailTransport.deliver({ from: "p@example.com", to: [ "listed@example.com" ], subject: "Report", text: "x",
          attachments: [ { filename: "report.pdf", content: pdf.bytes }, { filename: "../notes.csv", content: "a,b\n" } ] })
      end
    end

    capture = JSON.parse(File.read(File.join(dir, "#{response.fetch('id')}.json")))
    report, notes = capture.fetch("attachments")
    expect(report).to include("filename" => "report.pdf", "bytes" => pdf.bytesize, "sha256" => Digest::SHA256.hexdigest(pdf))
    expect(report["path"]).to eq("attachments/#{response.fetch('message_id')}/#{response.fetch('id')}-0-report.pdf")
    expect(File.binread(File.join(dir, report["path"]))).to eq(pdf)
    expect(notes).to include("filename" => "../notes.csv", "sha256" => Digest::SHA256.hexdigest("a,b\n"))
    expect(notes["path"]).to end_with("-1-notes.csv")
    expect(File.stat(File.join(dir, report["path"])).mode & 0o777).to eq(0o600)
  end
end
