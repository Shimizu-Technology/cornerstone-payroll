# frozen_string_literal: true

require "rails_helper"

RSpec.describe CornerstoneSentry do
  let(:synthetic_dsn) { "https://syntheticpublickey@o0.ingest.us.sentry.io/0" }
  let(:production_env) { ActiveSupport::StringInquirer.new("production") }
  let(:staging_rails_env) { ActiveSupport::StringInquirer.new("staging") }
  let(:development_env) { ActiveSupport::StringInquirer.new("development") }
  let(:test_env) { ActiveSupport::StringInquirer.new("test") }

  describe "initialization gating" do
    it "is not initialized in the test environment by default" do
      expect(Sentry.initialized?).to be(false)
    end

    it "does not initialize without SENTRY_DSN even in production" do
      expect(Sentry).not_to receive(:init)

      expect(described_class.enabled?(env: {}, rails_env: production_env)).to be(false)
      expect(described_class.init!(env: {}, rails_env: production_env)).to be(false)
      expect(described_class.init!(env: { "SENTRY_DSN" => "   " }, rails_env: production_env)).to be(false)
    end

    it "never initializes in test or development even when SENTRY_DSN is set" do
      expect(Sentry).not_to receive(:init)

      env = { "SENTRY_DSN" => synthetic_dsn, "DEPLOYMENT_ENV" => "staging" }
      expect(described_class.init!(env: env, rails_env: test_env)).to be(false)
      expect(described_class.init!(env: env, rails_env: development_env)).to be(false)
    end

    it "never initializes in DEPLOYMENT_ENV=local even when RAILS_ENV=production and SENTRY_DSN is set" do
      expect(Sentry).not_to receive(:init)

      env = { "SENTRY_DSN" => synthetic_dsn, "DEPLOYMENT_ENV" => "local" }
      expect(described_class.init!(env: env, rails_env: production_env)).to be(false)
    end

    it "enables in production or staging when SENTRY_DSN is present" do
      expect(
        described_class.enabled?(
          env: { "SENTRY_DSN" => synthetic_dsn, "DEPLOYMENT_ENV" => "production" },
          rails_env: production_env
        )
      ).to be(true)

      expect(
        described_class.enabled?(
          env: { "SENTRY_DSN" => synthetic_dsn, "DEPLOYMENT_ENV" => "staging" },
          rails_env: production_env
        )
      ).to be(true)

      expect(
        described_class.enabled?(
          env: { "SENTRY_DSN" => synthetic_dsn, "DEPLOYMENT_ENV" => "staging" },
          rails_env: staging_rails_env
        )
      ).to be(true)
    end
  end

  describe ".configure" do
    it "disables PII, data collection categories, tracing, profiling, logs, and unsafe breadcrumbs" do
      config = Sentry::Configuration.new
      described_class.configure(
        config,
        env: {
          "SENTRY_DSN" => synthetic_dsn,
          "DEPLOYMENT_ENV" => "production",
          "RENDER_GIT_COMMIT" => "abc1234def5678"
        },
        rails_env: production_env
      )

      expect(config.dsn.to_s).to eq(synthetic_dsn)
      expect(config.environment).to eq("production")
      expect(config.enabled_environments).to eq(%w[production staging])
      expect(config.release).to eq("abc1234def5678")

      expect(config.send_default_pii).to be(false)
      expect(config.data_collection.user_info).to be(false)
      expect(config.data_collection.cookies.mode).to eq(:off)
      expect(config.data_collection.http_headers.request.mode).to eq(:off)
      expect(config.data_collection.http_headers.response.mode).to eq(:off)
      expect(config.data_collection.http_bodies).to eq([])
      expect(config.data_collection.url_query_params.mode).to eq(:off)
      expect(config.data_collection.database_query_data).to be(false)
      expect(config.data_collection.graphql.document).to be(false)
      expect(config.data_collection.graphql.variables).to be(false)
      expect(config.data_collection.queues).to be(false)
      expect(config.data_collection.stack_frame_variables.mode).to eq(:off)

      expect(config.traces_sample_rate).to eq(0)
      expect(config.profiles_sample_rate).to be_nil
      expect(config.propagate_traces).to be(false)
      expect(config.rails.active_job_propagate_traces).to be(false)
      expect(config.rails.tracing_subscribers).to be_empty
      expect(config.rails.enable_db_query_source).to be(false)
      expect(config.rails.structured_logging.enabled).to be(false)
      expect(config.before_send_log.call(double("log"))).to be_nil

      expect(config.breadcrumbs_logger).to eq([])
      expect(config.rails.active_support_logger_subscription_items).to eq({})
    end
  end

  describe ".before_send" do
    let(:config) do
      Sentry::Configuration.new.tap do |cfg|
        described_class.configure(
          cfg,
          env: { "SENTRY_DSN" => synthetic_dsn, "DEPLOYMENT_ENV" => "production" },
          rails_env: production_env
        )
      end
    end

    def build_error_event(exception:, message: nil)
      event = Sentry::ErrorEvent.new(configuration: config, message: message)
      event.add_exception_interface(exception, mechanism: Sentry::Mechanism.new) if exception
      event
    end

    it "redacts SSN, EIN, routing/account numbers, and filtered params while tagging process_role" do
      allow(ProcessRole).to receive(:current).and_return(ProcessRole::EMPLOYEE_WEB)

      error = RuntimeError.new(
        "ACH failure for SSN 123-45-6789 (raw 123456789), EIN 12-3456789, routing 121000358, account 000123456789"
      )
      event = build_error_event(
        exception: error,
        message: "Batch failed: ssn 123-45-6789 ein 12-3456789 routing 121000358"
      )
      event.extra = {
        ssn: "123-45-6789",
        tin: "98-7654321",
        ein: "12-3456789",
        routing_number: "121000358",
        account_number: "000123456789",
        bank_account: "9988776655",
        gross_pay: "2500.00",
        routing_note: "failed with routing 121000358",
        summary: "failed with EIN 12-3456789 and account 000123456789"
      }
      event.contexts = {
        payroll: {
          net_pay: "1980.00",
          hourly_rate: "32.50",
          company_id: 42
        }
      }
      event.user = {
        id: "usr_opaque_1",
        role: "accountant",
        email: "person@example.test",
        username: "person",
        ip_address: "203.0.113.10"
      }
      event.rack_env = Rack::MockRequest.env_for(
        "https://api.example.test/api/v1/employees/42?ssn=123-45-6789&token=secret",
        "HTTP_AUTHORIZATION" => "Bearer synthetic-token",
        "HTTP_COOKIE" => "_session=synthetic"
      )
      event.request.data = { "ssn" => "123-45-6789", "routing_number" => "121000358", "company_id" => 42 }

      scrubbed = described_class.before_send(event)

      exception_value = scrubbed.exception.values.first.value
      expect(exception_value).not_to include("123-45-6789", "123456789", "12-3456789", "121000358", "000123456789")
      expect(exception_value).to include("[REDACTED]")

      expect(scrubbed.message).not_to include("123-45-6789", "12-3456789", "121000358")
      expect(scrubbed.message).to include("[REDACTED]")

      expect(scrubbed.extra).to include(
        ssn: "[FILTERED]",
        tin: "[FILTERED]",
        ein: "[FILTERED]",
        routing_number: "[FILTERED]",
        account_number: "[FILTERED]",
        bank_account: "[FILTERED]",
        gross_pay: "[FILTERED]",
        routing_note: "[FILTERED]",
        summary: "failed with EIN [REDACTED] and account [REDACTED]"
      )
      expect(scrubbed.contexts[:payroll]).to include(
        net_pay: "[FILTERED]",
        hourly_rate: "[FILTERED]",
        company_id: 42
      )

      expect(scrubbed.user).to eq(id: "usr_opaque_1", role: "accountant")
      expect(scrubbed.tags[:process_role]).to eq(ProcessRole::EMPLOYEE_WEB)

      expect(scrubbed.request.url).to eq("https://api.example.test/api/v1/employees/42")
      expect(scrubbed.request.query_string).to be_nil
      expect(scrubbed.request.headers).to eq({})
      expect(scrubbed.request.cookies).to eq({})
      expect(scrubbed.request.data).to eq(
        "ssn" => "[FILTERED]",
        "routing_number" => "[FILTERED]",
        "company_id" => 42
      )
    end

    it "redacts prefixed, space-separated, 18+ digit, URL-encoded, and email shapes" do
      raw = [
        "ssn123456789",
        "emp_123456789",
        "acct_123456789012",
        "123 45 6789",
        "12 3456789",
        "123%2D45%2D6789",
        "123456789012345678",
        "12345678901234567890",
        "jane.doe+payroll@example.test",
        "alerts@sub.example.co.uk"
      ].join(" ")

      redacted = described_class.redact_string(raw)

      expect(redacted).not_to include(
        "123456789",
        "123456789012",
        "123 45 6789",
        "12 3456789",
        "123%2D45%2D6789",
        "123456789012345678",
        "12345678901234567890",
        "jane.doe+payroll@example.test",
        "alerts@sub.example.co.uk"
      )
      expect(redacted).to eq(
        "ssn[REDACTED] emp_[REDACTED] acct_[REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED]"
      )
    end

    it "keeps only the first line of ActiveRecord::StatementInvalid and PG error exception values" do
      pg_error = ActiveRecord::RecordNotUnique.new(
        "PG::UniqueViolation: ERROR:  duplicate key value violates unique constraint \"index_employees_on_email\" for jane@example.test\n" \
        "DETAIL:  Key (email, full_name)=(jane@example.test, Jane Doe) already exists.\n" \
        "HINT:  Use a unique email."
      )
      event = build_error_event(exception: pg_error)

      scrubbed = described_class.before_send(event, { exception: pg_error })
      value = scrubbed.exception.values.first.value

      expect(value).to start_with(
        "PG::UniqueViolation: ERROR:  duplicate key value violates unique constraint \"index_employees_on_email\" for [REDACTED]"
      )
      expect(value).not_to include("\n", "DETAIL:", "Jane Doe", "jane@example.test", "HINT:")
    end

    it "keeps only the first line for PG::UniqueViolation even without a hint object" do
      pg_error = PG::UniqueViolation.new(
        "ERROR:  duplicate key value violates unique constraint \"employees_pkey\"\n" \
        "DETAIL:  Key (full_name)=(Jane Doe) already exists."
      )
      event = build_error_event(exception: pg_error)

      scrubbed = described_class.before_send(event)
      value = scrubbed.exception.values.first.value

      expect(value).to start_with("ERROR:  duplicate key value violates unique constraint \"employees_pkey\"")
      expect(value).not_to include("\n", "DETAIL:", "Jane Doe")
    end

    it "scrubs transaction, clears server_name, and redacts fingerprint strings" do
      event = build_error_event(exception: RuntimeError.new("Boom"))
      event.transaction = "GET /api/v1/employees/ssn123456789?token=tok_secret_value&email=jane@example.test"
      event.server_name = "prod-worker-01.internal"
      event.fingerprint = [ "{{ default }}", "emp_123456789", "jane@example.test", "12 3456789" ]

      scrubbed = described_class.before_send(event)

      expect(scrubbed.transaction).to eq("GET /api/v1/employees/ssn[REDACTED]")
      expect(scrubbed.server_name).to be_nil
      expect(scrubbed.fingerprint).to eq([ "{{ default }}", "emp_[REDACTED]", "[REDACTED]", "[REDACTED]" ])
    end

    it "preserves an ordinary error message without false positives" do
      ordinary = "Pay run 42 failed with HTTP 502 while rendering summary for period 2026-12"
      event = build_error_event(exception: RuntimeError.new(ordinary), message: ordinary)

      scrubbed = described_class.before_send(event)

      expect(scrubbed.exception.values.first.value).to include(ordinary)
      expect(scrubbed.exception.values.first.value).not_to include("[REDACTED]")
      expect(scrubbed.message).to eq(ordinary)
    end

    it "drops the event when the scrubber raises an exception" do
      event = build_error_event(exception: RuntimeError.new("SSN 123-45-6789"))
      allow(described_class).to receive(:redact_string).and_raise(RuntimeError, "scrubber failure")

      expect(described_class.before_send(event)).to be_nil
    end
  end

  describe "end-to-end Sentry::Client envelope scrubbing" do
    let(:sent_envelopes) { [] }
    let(:recording_transport_class) do
      envelopes = sent_envelopes
      Class.new(Sentry::Transport) do
        define_method(:send_data) do |data, _options = {}|
          envelopes << data
        end
      end
    end

    let(:client) do
      cfg = Sentry::Configuration.new
      described_class.configure(
        cfg,
        env: {
          "SENTRY_DSN" => synthetic_dsn,
          "DEPLOYMENT_ENV" => "production",
          "RENDER_GIT_COMMIT" => "abc1234def5678"
        },
        rails_env: production_env
      )
      cfg.background_worker_threads = 0
      cfg.transport.transport_class = recording_transport_class
      Sentry::Client.new(cfg)
    end

    it "transmits a serialized envelope containing none of the seeded sensitive values" do
      allow(ProcessRole).to receive(:current).and_return(ProcessRole::PAYROLL_WEB)

      db_error = ActiveRecord::RecordNotUnique.new(
        "PG::UniqueViolation: ERROR:  duplicate key value violates unique constraint \"index_employees_on_email\"\n" \
        "DETAIL:  Key (email, full_name, ssn)=(jane.doe@example.test, Jane Doe, 123-45-6789) already exists."
      )
      hint = { exception: db_error }
      scope = Sentry::Scope.new
      scope.set_user(
        id: "usr_opaque_7",
        role: "admin",
        email: "jane.doe@example.test",
        ip_address: "203.0.113.42"
      )
      scope.set_extras(
        note_line: "ssn123456789 emp_123456789 acct_123456789012 123 45 6789 12 3456789 12345678901234567890 jane.doe@example.test",
        ein: "12-3456789",
        routing_number: "121000358"
      )
      scope.set_fingerprint([ "{{ default }}", "emp_123456789", "jane.doe@example.test" ])
      scope.set_rack_env(
        Rack::MockRequest.env_for(
          "https://api.example.test/api/v1/employees?token=tok_secret_987654&ssn=123-45-6789",
          "REMOTE_ADDR" => "203.0.113.42",
          "HTTP_X_FORWARDED_FOR" => "203.0.113.42",
          "HTTP_AUTHORIZATION" => "Bearer tok_secret_987654"
        )
      )

      event = client.event_from_exception(db_error, hint)
      event.transaction = "POST /api/v1/employees/ssn123456789?token=tok_secret_987654"
      event.server_name = "secret-prod-host.internal"
      scope.apply_to_event(event, hint)
      client.send_event(event, hint)

      expect(sent_envelopes.size).to eq(1)
      envelope = sent_envelopes.first

      %w[
        123-45-6789
        123456789
        12-3456789
        121000358
        123456789012
        12345678901234567890
        jane.doe@example.test
        tok_secret_987654
        203.0.113.42
        secret-prod-host.internal
        DETAIL:
      ].each do |leaked|
        expect(envelope).not_to include(leaked)
      end
      expect(envelope).not_to include("123 45 6789")
      expect(envelope).not_to include("12 3456789")
      expect(envelope).not_to include("Jane Doe")

      expect(envelope).to include("duplicate key value violates unique constraint")
      expect(envelope).to include("[REDACTED]")
      expect(envelope).to include(ProcessRole::PAYROLL_WEB)
    end

    it "drops the event completely through Sentry::Client if scrubbing raises" do
      allow(described_class).to receive(:redact_string).and_raise(RuntimeError, "scrubber boom")

      err = RuntimeError.new("SSN 123-45-6789")
      event = client.event_from_exception(err, { exception: err })
      client.send_event(event, { exception: err })

      expect(sent_envelopes).to be_empty
    end
  end

  describe ".before_breadcrumb" do
    it "drops SQL and ActiveJob breadcrumbs" do
      sql_crumb = Sentry::Breadcrumb.new(category: "sql.active_record", message: "SELECT * FROM employees")
      job_crumb = Sentry::Breadcrumb.new(category: "perform.active_job", message: "PayrollSyncJob")

      expect(described_class.before_breadcrumb(sql_crumb)).to be_nil
      expect(described_class.before_breadcrumb(job_crumb)).to be_nil
    end

    it "redacts sensitive numbers, emails, filtered keys, and query strings from kept breadcrumbs" do
      crumb = Sentry::Breadcrumb.new(
        category: "http",
        message: "Webhook failed for ssn123456789 emp_123456789 acct_123456789012 123 45 6789 12 3456789 12345678901234567890 jane@example.test",
        data: {
          url: "https://api.example.test/hook?token=secret&ein=12-3456789",
          routing_number: "121000358",
          status: 500
        }
      )

      scrubbed = described_class.before_breadcrumb(crumb)

      expect(scrubbed.message).not_to include(
        "123456789",
        "123456789012",
        "123 45 6789",
        "12 3456789",
        "12345678901234567890",
        "jane@example.test"
      )
      expect(scrubbed.message).to include("[REDACTED]")
      expect(scrubbed.data[:url]).to eq("https://api.example.test/hook")
      expect(scrubbed.data[:routing_number]).to eq("[FILTERED]")
      expect(scrubbed.data[:status]).to eq(500)
    end

    it "drops the breadcrumb when scrubbing raises" do
      crumb = Sentry::Breadcrumb.new(category: "http", message: "SSN 123-45-6789")
      allow(described_class).to receive(:redact_string).and_raise(RuntimeError, "crumb boom")

      expect(described_class.before_breadcrumb(crumb)).to be_nil
    end
  end
end
