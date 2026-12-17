# frozen_string_literal: true

require "rails_helper"

RSpec.describe NewWebAddressAlertJob do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Example Grill\nBcc: x@example.test\u0007", subdomain_slug: "example-grill") }
  # Cornerstone staff, whose own company isn't the one being set up.
  let(:actor) { create(:user, company: create(:company, organization: company.organization), role: :org_admin, name: "Avery Admin") }
  let(:ready) { false }
  let(:sent) { [] }
  let(:activation) { activate!(company) }

  around do |example|
    saved = ENV.to_h
    ENV.update("ERROR_ALERT_RECIPIENTS" => "ops@example.test, backup@example.test", "ERROR_ALERT_FROM_EMAIL" => "alerts@example.test",
      "RESEND_API_KEY" => "re_synthetic_key")
    example.run
  ensure
    ENV.replace(saved)
  end

  before do
    allow(EmployeeLinks::SubdomainReadiness).to receive(:ready?) { ready }
    allow(Resend::Emails).to receive(:send) { |payload, options: {}| sent << payload.merge(options); { "id" => "sent" } }
  end

  def activate!(target)
    unless target.client_operating_profiles.exists?
      target.client_operating_profiles.create!(effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service",
        hours_source: "manual", employee_portal_enabled: true, options: { subdomain_enabled: true })
    end
    EmployeeAppActivation.activate!(company: target, part: EmployeeAppSwitch::SUBDOMAIN, actor: actor, checks: [])
  end

  def run!(row = activation)
    RlsSpecContext.strict { described_class.perform_now(row.company_id, row.id) }
  end

  it "tells the operations list the company, the address and who turned it on" do
    run!
    expect(sent.size).to eq(1)
    expect(sent.first).to include(to: %w[ops@example.test backup@example.test], from: "alerts@example.test",
      subject: "Web address to check: Example Grill Bcc: x@example.test", idempotency_key: "new-web-address-#{activation.id}")
    expect(sent.first[:text]).to include("Address: example-grill.shimizu-technology.com", "Turned on by: Avery Admin")
    expect(sent.first[:text].lines.map(&:strip)).not_to include("Bcc: x@example.test")
  end

  it "says when it was turned on and checked, in Guam time, and to check again before setting it up" do
    travel_to(Time.utc(2026, 12, 17, 10, 5)) { activation }
    travel_to(Time.utc(2026, 12, 17, 10, 7)) { run! }
    expect(sent.sole[:text]).to include("turned on at Dec 17, 2026 8:05 PM Guam time.",
      "It wasn't responding when we checked at Dec 17, 2026 8:07 PM Guam time.",
      "Before setting it up, check that it's still turned on and still not responding.")
  end

  it "sends the same text again when a failed delivery is retried later" do
    tries = []
    allow(Resend::Emails).to receive(:send) do |payload, options: {}|
      tries << payload.merge(options)
      raise Timeout::Error if tries.one?

      { "id" => "sent" }
    end
    previous_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    run!
    retried = ActiveJob::Base.queue_adapter.enqueued_jobs.sole
    travel(10.minutes) { RlsSpecContext.strict { ActiveJob::Base.execute(retried) } }
    expect(tries.size).to eq(2)
    expect(tries.uniq.size).to eq(1)
  ensure
    ActiveJob::Base.queue_adapter = previous_adapter if previous_adapter
  end

  it "reuses the same idempotency key on a retry, so one turn-on is one email, and a later turn-on is another" do
    2.times { run! }
    expect(sent.map { |mail| mail[:idempotency_key] }.uniq.size).to eq(1)

    run!(activate!(company))
    expect(sent.map { |mail| mail[:idempotency_key] }.uniq.size).to eq(2)
  end

  context "when the address already opens the employee app" do
    let(:ready) { true }

    it "sends nothing" do
      run!
      expect(sent).to be_empty
    end
  end

  it "sends nothing for a demo company, or once the address is turned off again" do
    run!(activate!(create(:company, demo: true, subdomain_slug: "harborfinch")))
    EmployeeAppActivation.revoke!(company: company, parts: [ activation.part ], actor: actor, reason: "Not yet")
    run!
    expect(sent).to be_empty
  end

  it "sends nothing once the company has no usable address" do
    activation
    company.update_columns(subdomain_slug: nil)
    run!
    company.update_columns(subdomain_slug: "example-grill", active: false)
    run!
    expect(sent).to be_empty
  end

  it "sends nothing while operations alerts aren't set up" do
    ENV["ERROR_ALERT_RECIPIENTS"] = " "
    run!
    expect(sent).to be_empty
  end

  it "reports a queue failure instead of raising it" do
    allow(described_class).to receive(:perform_later).and_raise(ActiveJob::EnqueueError)
    expect(Rails.error).to receive(:report).with(instance_of(ActiveJob::EnqueueError), hash_including(handled: true))
    expect { described_class.enqueue_for(activation) }.not_to raise_error
  end
end
