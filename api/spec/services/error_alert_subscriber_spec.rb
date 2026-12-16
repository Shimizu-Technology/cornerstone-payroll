# frozen_string_literal: true

require "rails_helper"
require "rake"
require "tmpdir"

RSpec.describe ErrorAlertSubscriber do
  let(:prod_env) do
    {
      "DEPLOYMENT_ENV" => "production",
      "ERROR_ALERT_RECIPIENTS" => "admin@shimizu-technology.com, backup@shimizu-technology.com",
      "RESEND_API_KEY" => "re_synthetic_key",
      "RESEND_FROM_EMAIL" => "alerts@shimizu-technology.com",
      "RENDER_GIT_COMMIT" => "abc123def4567890"
    }
  end

  around do |example|
    old = ENV.to_h
    example.run
  ensure
    ENV.replace(old)
  end

  describe "no-op when unconfigured" do
    it "does nothing when ERROR_ALERT_RECIPIENTS is unset or blank" do
      expect(Resend::Emails).not_to receive(:send)

      [ prod_env.except("ERROR_ALERT_RECIPIENTS"), prod_env.merge("ERROR_ALERT_RECIPIENTS" => "  , ") ].each do |env|
        subscriber = described_class.new(env: env)
        expect(subscriber.report(RuntimeError.new("boom"), handled: false, severity: :error, context: {})).to be_nil
      end
    end

    it "ignores info severity and deprecation reports" do
      expect(Resend::Emails).not_to receive(:send)
      subscriber = described_class.new(env: prod_env)

      expect(subscriber.report(RuntimeError.new("note"), handled: true, severity: :info, context: {})).to be_nil
      expect(subscriber.report(RuntimeError.new("old"), handled: true, severity: :warning, context: {}, source: "deprecation.active_support")).to be_nil
    end
  end

  describe "runner errors, exits, and signals" do
    let(:sent) { [] }

    before do
      allow(Resend::Emails).to receive(:send) { |payload| sent << payload; { "id" => "alert-#{sent.size}" } }
    end

    it "skips uncaught rails runner errors by default" do
      result = described_class.new(env: prod_env).report(
        NameError.new("uninitialized constant Guess"), handled: false, severity: :error, context: {}, source: "application.runner.railties"
      )

      expect(result).to be_nil
      expect(sent).to be_empty
    end

    it "sends runner errors when ERROR_ALERT_INCLUDE_RUNNER=true" do
      described_class.new(env: prod_env.merge("ERROR_ALERT_INCLUDE_RUNNER" => "true")).report(
        NameError.new("uninitialized constant Guess"), handled: false, severity: :error, context: {}, source: "application.runner.railties"
      )

      expect(sent.size).to eq(1)
      expect(sent.first[:subject]).to include("NameError")
    end

    it "never sends SystemExit, SignalException, or Interrupt from any source" do
      subscriber = described_class.new(env: prod_env.merge("ERROR_ALERT_INCLUDE_RUNNER" => "true"))

      [ SystemExit.new(1), SignalException.new("TERM"), Interrupt.new ].each do |error|
        [ nil, "application.action_dispatch", "application.solid_queue", "application.runner.railties" ].each do |source|
          expect(subscriber.report(error, handled: false, severity: :error, context: {}, source: source)).to be_nil
        end
      end
      expect(sent).to be_empty
    end

    it "still sends web request and background job errors" do
      subscriber = described_class.new(env: prod_env)

      subscriber.report(RuntimeError.new("web boom"), handled: false, severity: :error, context: {}, source: "application.action_dispatch")
      subscriber.report(RuntimeError.new("job boom"), handled: false, severity: :error, context: { job_class: "ProcessPayrollJob" }, source: "application.solid_queue")

      expect(sent.size).to eq(2)
    end

    it "still sends Tax document scanner alerts" do
      described_class.new(env: prod_env).report(
        TaxDocumentScanner::InfectedDocumentAlert.new("tax_return_documents id=42 status=infected"),
        handled: true, severity: :error, context: { job_class: "ScanTaxReturnDocumentJob" }, source: "tax_document_scanner"
      )

      expect(sent.size).to eq(1)
      expect(sent.first[:subject]).to include("TaxDocumentScanner::InfectedDocumentAlert")
    end

    it "still sends the recovery drill alert, including when run inside rails runner" do
      load Rails.root.join("lib/tasks/operations_backups_and_alerts.rake") unless Rake::Task.task_defined?("operations:error_alert:test")
      task = Rake::Task["operations:error_alert:test"]
      subscriber = described_class.new(env: prod_env)
      Rails.error.subscribe(subscriber)

      begin
        Rails.application.executor.wrap(source: "application.runner.railties") do
          expect { task.execute }.to output(/error_alert_test_dispatched/).to_stdout
        end
      ensure
        Rails.error.unsubscribe(subscriber)
      end

      expect(sent.size).to eq(1)
      expect(sent.first[:subject]).to include("StandardError")
      expect(sent.first[:text]).to include("Synthetic recovery drill error alert test")
    end
  end

  describe "scrubbed payload and safe metadata" do
    it "sends only safe fields and excludes params, headers, bodies, user names, and PII" do
      ENV["DEPLOYMENT_ENV"] = "production"
      ENV["RESEND_API_KEY"] = "re_synthetic_key"

      fake_request = double("Request", request_id: "req-42-safe")
      fake_controller_class = Class.new do
        def self.name
          "Api::V1::PayPeriodsController"
        end

        attr_reader :action_name, :request

        def initialize(action_name:, request:)
          @action_name = action_name
          @request = request
        end
      end
      fake_controller = fake_controller_class.new(action_name: "commit", request: fake_request)

      delivered_payload = nil
      expect(Resend::Emails).to receive(:send) do |payload|
        delivered_payload = payload
        { "id" => "alert-1" }
      end

      subscriber = described_class.new(env: prod_env)
      error = StandardError.new("Failed for jane@example.test SSN 123-45-6789 routing 021000021")

      subscriber.report(
        error,
        handled: false,
        severity: :error,
        context: {
          controller: fake_controller,
          params: { ssn: "999-88-7777", bank_account: "001122334455" },
          headers: { "Authorization" => "Bearer supersecretheadervalue" },
          body: "raw-request-body-secret",
          user_name: "Jane Private Employee",
          record: { legal_name: "Sensitive Corp" }
        },
        source: "application.action_dispatch"
      )

      expect(delivered_payload[:from]).to eq("alerts@shimizu-technology.com")
      expect(delivered_payload[:to]).to eq(%w[admin@shimizu-technology.com backup@shimizu-technology.com])
      expect(delivered_payload[:subject]).to eq("[Cornerstone Payroll][production] StandardError in Api::V1::PayPeriodsController#commit")

      body = delivered_payload[:text]
      expect(body).to include(
        "Exception: StandardError",
        "Location: Api::V1::PayPeriodsController#commit",
        "Request ID: req-42-safe",
        "Release: abc123def4567890",
        "Environment: production",
        "[REDACTED_EMAIL]",
        "[REDACTED_SSN]",
        "[REDACTED_NUMBER]"
      )
      [
        "jane@example.test",
        "123-45-6789",
        "021000021",
        "999-88-7777",
        "001122334455",
        "supersecretheadervalue",
        "raw-request-body-secret",
        "Jane Private Employee",
        "Sensitive Corp"
      ].each do |leaked|
        expect(body).not_to include(leaked)
      end
    end

    it "redacts database values, dotted SSNs, grouped account numbers, and portal tokens in the email" do
      token = "3a7bd3e2360a3d29eea436fcfb7e44c735d117c42d1c1835420b6b9942dd4f1b"
      delivered = []
      allow(Resend::Emails).to receive(:send) do |payload|
        delivered << payload
        { "id" => "alert-#{delivered.size}" }
      end
      subscriber = described_class.new(env: prod_env)

      db_error = ActiveRecord::RecordNotUnique.new(
        "PG::UniqueViolation: ERROR:  duplicate key value violates unique constraint \"index_tax_clients_on_name\"\n" \
        "DETAIL:  Key (name, ssn)=(Jane Doe, 123.45.6789) already exists.\n" \
        ": INSERT INTO \"tax_clients\" (\"name\") VALUES ('Jane Doe')"
      )
      cast_error = ActiveRecord::StatementInvalid.new(
        "PG::InvalidTextRepresentation: ERROR: invalid input syntax for type integer: \"Jane Doe\""
      )
      wrapped = begin
        begin
          raise cast_error
        rescue ActiveRecord::StatementInvalid
          raise ArgumentError, "Lookup failed: invalid input syntax for type integer: \"Jane Doe\""
        end
      rescue ArgumentError => e
        e
      end
      plain_error = RuntimeError.new(
        "Invite #{token} failed for 123.45.6789, account 1234 5678 9012, file Smith_2025_W-2.pdf"
      )

      subscriber.report(db_error, handled: false, severity: :error, context: { controller_action: "TaxClientsController#create" })
      subscriber.report(wrapped, handled: false, severity: :error, context: { controller_action: "TaxClientsController#show" })
      subscriber.report(plain_error, handled: false, severity: :error, context: { controller_action: "TaxPortal::InvitationsController#redeem" })

      expect(delivered.size).to eq(3)
      bodies = delivered.map { |payload| payload[:text] }
      expect(bodies[0]).to include(
        "Message: PG::UniqueViolation: ERROR: duplicate key value violates unique constraint \"index_tax_clients_on_name\"\n"
      )
      expect(bodies[1]).to include("Message: Lookup failed: invalid input syntax for type integer: \"[REDACTED_VALUE]\"")
      expect(bodies[2]).to include(
        "Message: Invite [REDACTED_TOKEN] failed for [REDACTED_SSN], account [REDACTED_NUMBER], file [REDACTED_FILE].pdf"
      )
      [ "Jane Doe", "123.45.6789", "1234 5678 9012", token, "Smith_2025_W-2", "DETAIL", "INSERT INTO" ].each do |leaked|
        bodies.each { |body| expect(body).not_to include(leaked) }
      end
    end

    it "still sends a minimal alert when scrubbing raises" do
      delivered = nil
      allow(Resend::Emails).to receive(:send) do |payload|
        delivered = payload
        { "id" => "alert-1" }
      end
      allow(ErrorAlertScrubber).to receive(:scrub).and_raise(Regexp::TimeoutError, "regexp match timeout")
      allow(Rails.logger).to receive(:error)

      result = described_class.new(env: prod_env).report(
        RuntimeError.new("SSN 123-45-6789"),
        handled: false, severity: :error, context: { controller_action: "PayPeriodsController#commit" }
      )

      expect(result).not_to be_nil
      expect(delivered[:text]).to include("Message: [Message omitted: scrubber error]", "Location: PayPeriodsController#commit")
      expect(delivered[:text]).not_to include("123-45-6789")
      expect(Rails.logger).to have_received(:error).with("[ErrorAlert] Scrubber failed: Regexp::TimeoutError")
    end

    it "extracts job class location for ActiveJob and Solid Queue errors" do
      ENV["DEPLOYMENT_ENV"] = "production"
      ENV["RESEND_API_KEY"] = "re_synthetic_key"

      delivered = nil
      expect(Resend::Emails).to receive(:send) do |payload|
        delivered = payload
        { "id" => "alert-job" }
      end

      subscriber = described_class.new(env: prod_env)
      subscriber.report(
        RuntimeError.new("worker failed"),
        handled: false,
        severity: :error,
        context: { job_class: "PostEmployeePayStubsJob" },
        source: "application.solid_queue"
      )

      expect(delivered[:subject]).to include("RuntimeError in PostEmployeePayStubsJob")
      expect(delivered[:text]).to include("Location: PostEmployeePayStubsJob", "Request ID: none")
    end
  end

  describe "throttling" do
    it "allows at most one email per fingerprint per hour and enforces a daily cap" do
      ENV["DEPLOYMENT_ENV"] = "production"
      ENV["RESEND_API_KEY"] = "re_synthetic_key"

      current_time = Time.utc(2026, 12, 6, 10, 0, 0)
      throttle = ErrorAlertThrottle.new(
        fingerprint_window_seconds: 3600,
        daily_cap: 2,
        cache: ActiveSupport::Cache::NullStore.new,
        now: -> { current_time }
      )
      subscriber = described_class.new(env: prod_env, throttle: throttle, now: -> { current_time })

      sent_subjects = []
      allow(Resend::Emails).to receive(:send) do |payload|
        sent_subjects << payload[:subject]
        { "id" => "msg-#{sent_subjects.size}" }
      end

      # First occurrence for fingerprint A sends.
      subscriber.report(RuntimeError.new("a1"), handled: false, severity: :error, context: { job_class: "JobA" })
      # Repeat within 1 hour for fingerprint A is throttled.
      current_time += 30.minutes
      subscriber.report(RuntimeError.new("a2"), handled: false, severity: :error, context: { job_class: "JobA" })
      # Different fingerprint B sends (hits daily cap of 2).
      subscriber.report(ArgumentError.new("b1"), handled: false, severity: :error, context: { job_class: "JobB" })
      # Third unique fingerprint C on same UTC day is blocked by daily cap.
      subscriber.report(KeyError.new("c1"), handled: false, severity: :error, context: { job_class: "JobC" })
      # Fingerprint A after >1 hour is still blocked by same-day cap.
      current_time += 40.minutes
      subscriber.report(RuntimeError.new("a3"), handled: false, severity: :error, context: { job_class: "JobA" })

      expect(sent_subjects.size).to eq(2)
      expect(sent_subjects[0]).to include("RuntimeError in JobA")
      expect(sent_subjects[1]).to include("ArgumentError in JobB")

      # Next UTC day resets the daily cap and expired fingerprint sends again.
      current_time = Time.utc(2026, 12, 7, 0, 5, 0)
      subscriber.report(RuntimeError.new("a4"), handled: false, severity: :error, context: { job_class: "JobA" })
      expect(sent_subjects.size).to eq(3)
    end

    it "still sends once and throttles repeats if Rails.cache raises during a database outage" do
      ENV["DEPLOYMENT_ENV"] = "production"
      ENV["RESEND_API_KEY"] = "re_synthetic_key"

      broken_cache = instance_double(ActiveSupport::Cache::MemoryStore)
      allow(broken_cache).to receive(:read).and_raise(ActiveRecord::ConnectionNotEstablished, "db down")

      throttle = ErrorAlertThrottle.new(fingerprint_window_seconds: 3600, daily_cap: 10, cache: broken_cache)
      subscriber = described_class.new(env: prod_env, throttle: throttle)

      expect(Resend::Emails).to receive(:send).once.and_return({ "id" => "db-down-1" })

      2.times do
        subscriber.report(ActiveRecord::ConnectionNotEstablished.new("db down"), handled: false, severity: :error, context: { job_class: "JobA" })
      end
    end
  end

  describe "resilience" do
    it "never raises into the caller when the transport fails" do
      failing_transport = double("Transport", available?: true)
      allow(failing_transport).to receive(:deliver).and_raise(Net::OpenTimeout, "resend unreachable")

      subscriber = described_class.new(env: prod_env, transport: failing_transport)
      expect(Rails.logger).to receive(:error).with("[ErrorAlert] Failed to dispatch alert: Net::OpenTimeout")

      expect do
        result = subscriber.report(RuntimeError.new("boom"), handled: false, severity: :error, context: { job_class: "JobA" })
        expect(result).to be_nil
      end.not_to raise_error
    end

    it "keeps blocking when delivery makes two nested reports from different locations" do
      subscriber = nil
      reentrant_transport = double("Transport", available?: true)
      allow(reentrant_transport).to receive(:deliver) do |_payload|
        subscriber.report(RuntimeError.new("nested one"), handled: false, severity: :error, context: { job_class: "JobB" })
        subscriber.report(RuntimeError.new("nested two"), handled: false, severity: :error, context: { job_class: "JobC" })
        { "id" => "outer" }
      end

      subscriber = described_class.new(env: prod_env, transport: reentrant_transport)
      expect(reentrant_transport).to receive(:deliver).once

      subscriber.report(RuntimeError.new("outer"), handled: false, severity: :error, context: { job_class: "JobA" })
    end

    it "prevents recursive alert dispatch if a nested report fires during delivery" do
      subscriber = nil
      reentrant_transport = double("Transport", available?: true)
      allow(reentrant_transport).to receive(:deliver) do |_payload|
        subscriber.report(RuntimeError.new("nested"), handled: false, severity: :error, context: { job_class: "JobB" })
        { "id" => "outer" }
      end

      subscriber = described_class.new(env: prod_env, transport: reentrant_transport)
      expect(reentrant_transport).to receive(:deliver).once

      subscriber.report(RuntimeError.new("outer"), handled: false, severity: :error, context: { job_class: "JobA" })
    end
  end

  describe "staging and local outbound containment" do
    it "captures non-allowlisted recipients in staging with zero Resend calls" do
      ENV["DEPLOYMENT_ENV"] = "staging"
      ENV["STAGING_TESTER_BINDINGS"] = '[{"user_id":1,"email":"tester@example.test","clerk_subject":"user_tester1"}]'
      ENV.delete("STAGING_MAIL_ALLOWLIST")

      expect(Resend::Emails).not_to receive(:send)

      subscriber = described_class.new(env: prod_env.merge("DEPLOYMENT_ENV" => "staging"))
      result = subscriber.report(RuntimeError.new("staging boom"), handled: false, severity: :error, context: { job_class: "JobA" })

      expect(result).to include("staging_captured" => true)
    end

    it "prefixes and filters recipients to the staging allowlist when allowed" do
      ENV["DEPLOYMENT_ENV"] = "staging"
      ENV["STAGING_TESTER_BINDINGS"] = '[{"user_id":1,"email":"tester@example.test","clerk_subject":"user_tester1"}]'
      ENV["STAGING_MAIL_ALLOWLIST"] = "tester@example.test"

      expect(Resend::Emails).to receive(:send).with(
        hash_including(
          to: [ "tester@example.test" ],
          subject: start_with("[STAGING] [Cornerstone Payroll][staging]")
        )
      ).and_return({ "id" => "staging-ok" })

      env = prod_env.merge(
        "DEPLOYMENT_ENV" => "staging",
        "ERROR_ALERT_RECIPIENTS" => "tester@example.test, external@example.test"
      )
      subscriber = described_class.new(env: env)
      subscriber.report(RuntimeError.new("staging test"), handled: false, severity: :error, context: { job_class: "JobA" })
    end

    it "captures alerts to LOCAL_MAIL_CAPTURE_DIR in local mode with zero Resend calls" do
      Dir.mktmpdir("local-error-alerts-") do |dir|
        ENV["DEPLOYMENT_ENV"] = "local"
        ENV["LOCAL_MAIL_CAPTURE_DIR"] = dir

        expect(Resend::Emails).not_to receive(:send)

        env = prod_env.merge("DEPLOYMENT_ENV" => "local", "LOCAL_MAIL_CAPTURE_DIR" => dir).except("RESEND_API_KEY")
        subscriber = described_class.new(env: env)
        result = subscriber.report(RuntimeError.new("local test SSN 123-45-6789"), handled: false, severity: :error, context: { job_class: "JobA" })

        expect(result).to include("local_captured" => true)
        files = Dir.glob(File.join(dir, "*.json"))
        expect(files.size).to eq(1)
        captured = JSON.parse(File.read(files.first))
        expect(captured["text"]).to include("[REDACTED_SSN]")
        expect(captured["text"]).not_to include("123-45-6789")
      end
    end
  end

  describe "deduplication and location fallback" do
    it "sends one email when the same failed job is reported by failed_with and then by the app executor" do
      sent = []
      allow(Resend::Emails).to receive(:send) { |payload| sent << payload; { "id" => "dedupe-#{sent.size}" } }
      subscriber = described_class.new(env: prod_env)
      boom = RuntimeError.new("job failed")

      subscriber.report(boom, handled: false, severity: :error, context: { job_class: "PostEmployeePayStubsJob" }, source: "application.solid_queue")
      subscriber.report(boom, handled: false, severity: :error, context: {}, source: "application.solid_queue")

      expect(sent.size).to eq(1)
      expect(sent.first[:subject]).to include("RuntimeError in PostEmployeePayStubsJob")
    end

    it "uses the first app frame as the location so unrelated handled errors are throttled separately" do
      sent = []
      allow(Resend::Emails).to receive(:send) { |payload| sent << payload; { "id" => "frame-#{sent.size}" } }
      subscriber = described_class.new(env: prod_env)

      first = StandardError.new("one")
      first.set_backtrace([ "/opt/render/project/src/api/app/jobs/post_employee_pay_stubs_job.rb:26:in 'PostEmployeePayStubsJob#perform'" ])
      second = StandardError.new("two")
      second.set_backtrace([ "/opt/render/project/src/api/app/models/audit_log.rb:57:in 'AuditLog.record!'" ])

      subscriber.report(first, handled: true, severity: :warning, context: { payroll_item_id: 1 })
      subscriber.report(second, handled: true, severity: :warning, context: { request_id: "req-1" })

      expect(sent.map { |payload| payload[:subject] }).to contain_exactly(
        a_string_including("StandardError in app/jobs/post_employee_pay_stubs_job.rb:perform"),
        a_string_including("StandardError in app/models/audit_log.rb:record!")
      )
      # The location drops line numbers. Match the file:line pairs, not bare
      # ":26"/":57", which a timestamp in the alert can contain.
      expect(sent.map { |payload| payload[:text] }.join).not_to include("post_employee_pay_stubs_job.rb:26", "audit_log.rb:57")
    end
  end

  describe PayrollTelemetry::SolidQueueFailureReporting do
    it "reports Solid Queue job failures to Rails.error with job_class after recording failure" do
      base_class = Class.new do
        attr_reader :recorded

        def job
          Struct.new(:class_name).new("SyncEffectiveCompensationJob")
        end

        def failed_with(error)
          @recorded = error
          :recorded
        end
      end
      base_class.prepend(described_class)

      execution = base_class.new
      boom = RuntimeError.new("queue worker failure")

      expect(Rails.error).to receive(:report).with(
        boom,
        handled: false,
        severity: :error,
        context: { job_class: "SyncEffectiveCompensationJob" },
        source: "application.solid_queue"
      )

      expect(execution.failed_with(boom)).to eq(:recorded)
      expect(execution.recorded).to eq(boom)
    end

    it "does not raise from failed_with if error reporting raises" do
      base_class = Class.new do
        def job
          Struct.new(:class_name).new("PostEmployeePayStubsJob")
        end

        def failed_with(_error)
          :recorded
        end
      end
      base_class.prepend(described_class)

      allow(Rails.error).to receive(:report).and_raise(StandardError, "alerter crash")
      expect(Rails.logger).to receive(:error).with("[ErrorAlert] Solid Queue failure report error: StandardError")

      expect(base_class.new.failed_with(RuntimeError.new("job boom"))).to eq(:recorded)
    end
  end
end
