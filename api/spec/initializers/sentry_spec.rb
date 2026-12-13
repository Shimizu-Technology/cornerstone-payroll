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

    describe "shared redaction vectors (mirrored by web/src/lib/sentry.test.tsx)" do
      vectors = JSON.parse(Rails.root.join("spec/fixtures/files/sentry_redaction_vectors.json").read)

      vectors.fetch("redacted").each do |vector|
        it "redacts #{vector.fetch('input').inspect}" do
          expect(described_class.redact_string(vector.fetch("input"))).to eq(vector.fetch("expected"))
        end
      end

      vectors.fetch("preserved").each do |text|
        it "leaves ordinary text #{text.inspect} unchanged" do
          expect(described_class.redact_string(text)).to eq(text)
        end
      end

      vectors.fetch("database").each do |vector|
        it "redacts database #{vector.fetch('kind')} #{vector.fetch('input').inspect}" do
          redacted =
            if vector.fetch("kind") == "db_message"
              described_class.redact_string(described_class.redact_db_message(vector.fetch("input")))
            else
              described_class.redact_string(vector.fetch("input"))
            end

          expect(redacted).to eq(vector.fetch("expected"))
        end
      end
    end

    describe "database error values" do
      {
        "PG::InvalidTextRepresentation: ERROR:  invalid input syntax for type integer: \"Jane Doe\"" =>
          "PG::InvalidTextRepresentation: ERROR:  invalid input syntax for type integer: \"[REDACTED]\"",
        "PG::InvalidTextRepresentation: ERROR:  invalid input syntax for type uuid: \"O\"Brien 2025\"" =>
          "PG::InvalidTextRepresentation: ERROR:  invalid input syntax for type uuid: \"[REDACTED]\"",
        "PG::InvalidTextRepresentation: ERROR:  invalid input value for enum filing_status: \"Jane's status\"" =>
          "PG::InvalidTextRepresentation: ERROR:  invalid input value for enum filing_status: \"[REDACTED]\"",
        "PG::InvalidDatetimeFormat: ERROR:  invalid input syntax for type date: \"May 15 Jane\"" =>
          "PG::InvalidDatetimeFormat: ERROR:  invalid input syntax for type date: \"[REDACTED]\"",
        "PG::NumericValueOutOfRange: ERROR:  value \"4500.25\" is out of range for type smallint" =>
          "PG::NumericValueOutOfRange: ERROR:  value \"[REDACTED]\" is out of range for type smallint",
        "PG::SyntaxError: ERROR:  syntax error at or near \"Jane\"" =>
          "PG::SyntaxError: ERROR:  syntax error at or near \"[REDACTED]\"",
        "PG::UniqueViolation: ERROR:  duplicate key value violates unique constraint \"index_tax_clients_on_name\"" =>
          "PG::UniqueViolation: ERROR:  duplicate key value violates unique constraint \"index_tax_clients_on_name\"",
        "PG::StringDataRightTruncation: ERROR:  value too long for type character varying(255)" =>
          "PG::StringDataRightTruncation: ERROR:  value too long for type character varying(255)",
        "PG::NotNullViolation: ERROR:  null value in column \"name\" of relation \"tax_clients\" violates not-null constraint" =>
          "PG::NotNullViolation: ERROR:  null value in column \"name\" of relation \"tax_clients\" violates not-null constraint",
        "PG::ForeignKeyViolation: ERROR:  insert or update on table \"tax_documents\" violates foreign key constraint \"fk_rails_1\"" =>
          "PG::ForeignKeyViolation: ERROR:  insert or update on table \"tax_documents\" violates foreign key constraint \"fk_rails_1\"",
        "PG::CharacterNotInRepertoire: ERROR:  invalid byte sequence for encoding \"UTF8\": 0x00" =>
          "PG::CharacterNotInRepertoire: ERROR:  invalid byte sequence for encoding \"UTF8\": 0x00"
      }.each do |raw, expected|
        it "turns #{raw.inspect} into #{expected.inspect}" do
          error = ActiveRecord::StatementInvalid.new(raw)
          event = build_error_event(exception: error)

          scrubbed = described_class.before_send(event, { exception: error })

          expect(scrubbed.exception.values.first.value).to eq("#{expected} (ActiveRecord::StatementInvalid)")
        end
      end

      it "redacts DETAIL key values and failing rows wherever they appear" do
        {
          "DETAIL:  Key (email, full_name)=(jane@example.test, Jane (Jo) Doe) already exists." =>
            "DETAIL:  Key (email, full_name)=([REDACTED]) already exists.",
          "DETAIL:  Key (tax_client_id)=(42) is not present in table \"tax_clients\"." =>
            "DETAIL:  Key (tax_client_id)=([REDACTED]) is not present in table \"tax_clients\".",
          "DETAIL:  Failing row contains (7, Jane Doe, 2025, single, 1234.56)." =>
            "DETAIL:  Failing row contains ([REDACTED])."
        }.each do |raw, expected|
          expect(described_class.redact_string(raw)).to eq(expected)
        end
      end

      it "redacts a non-DB error's ordinary quoted text only through the shared patterns" do
        ordinary = "Couldn't find TaxReturn with 'id'=\"17\""
        event = build_error_event(exception: ActiveRecord::RecordNotFound.new(ordinary))

        expect(described_class.before_send(event).exception.values.first.value).to eq("#{ordinary} (ActiveRecord::RecordNotFound)")
      end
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

    it "keeps request paths, redacts every query value, and drops fragments" do
      event = build_error_event(exception: RuntimeError.new("Boom"))
      event.rack_env = Rack::MockRequest.env_for(
        "https://api.example.test/api/v1/tax_portal/invitations/redeem?token=9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08&q=Jane+Doe&page=2"
      )
      # sentry-ruby leaves the query out of request.url when url_query_params is off.
      event.request.url = "#{event.request.url}?token=9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08&q=Jane+Doe"

      scrubbed = described_class.before_send(event)

      expect(scrubbed.request.url).to eq(
        "https://api.example.test/api/v1/tax_portal/invitations/redeem?token=[REDACTED]&q=[REDACTED]"
      )
      expect(scrubbed.request.query_string).to be_nil
      expect(described_class.redact_url_query("/tax/returns/17?tab=documents#token=abc")).to eq("/tax/returns/17?tab=[REDACTED]")
      expect(described_class.redact_url_query("/tax/returns/17?Smith_2025_W2.pdf")).to eq("/tax/returns/17?[REDACTED]")
      expect(described_class.redact_url_query("/tax/returns/17")).to eq("/tax/returns/17")
    end

    it "keeps well-formed trace and span IDs while scrubbing the rest of the contexts" do
      event = build_error_event(exception: RuntimeError.new("Boom"))
      event.contexts = {
        trace: {
          trace_id: "0123456789abcdef0123456789abcdef",
          span_id: "0123456789abcdef",
          parent_span_id: "span 9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
          description: "digest 9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
        }
      }

      scrubbed = described_class.before_send(event)

      expect(scrubbed.contexts[:trace]).to include(
        trace_id: "0123456789abcdef0123456789abcdef",
        span_id: "0123456789abcdef",
        parent_span_id: "span [REDACTED]",
        description: "digest [REDACTED]"
      )
    end

    it "scrubs Tax Client Portal tokens, digests, and document names from messages and breadcrumbs" do
      token = "3a7bd3e2360a3d29eea436fcfb7e44c735d117c42d1c1835420b6b9942dd4f1b"
      error = RuntimeError.new("Invite #{token} failed for Jane_Doe_2025_1040.pdf")
      event = build_error_event(exception: error, message: "digest #{token}")
      event.breadcrumbs = Sentry::BreadcrumbBuffer.new
      event.breadcrumbs.record(
        Sentry::Breadcrumb.new(
          category: "http",
          message: "POST /api/v1/tax_portal/invitations/redeem",
          data: { path: "/api/v1/tax_portal/invitations/redeem?token=#{token}", token: token, status: 404 }
        )
      )

      scrubbed = described_class.before_send(event)
      crumb = scrubbed.breadcrumbs.buffer.compact.first

      expect(scrubbed.exception.values.first.value).to eq("Invite [REDACTED] failed for [REDACTED].pdf (RuntimeError)")
      expect(scrubbed.message).to eq("digest [REDACTED]")
      expect(crumb.data[:path]).to eq("/api/v1/tax_portal/invitations/redeem?token=[REDACTED]")
      expect(crumb.data[:token]).to eq("[FILTERED]")
      expect(crumb.data[:status]).to eq(404)
    end

    it "filters tags by key and scrubs tax and portal keys in extra and contexts" do
      event = build_error_event(exception: RuntimeError.new("Boom"))
      event.tags = { ssn: "123-45-6789", search: "Jane Doe", feature: "tax_portal" }
      event.extra = { filename: "Jane Doe W-2.pdf", client_display_name: "Jane Doe", q: "Jane", tax_return_id: 17 }
      event.contexts = { portal: { checksum_sha256: "abc", filing_status: "single", stage: "review" } }

      scrubbed = described_class.before_send(event)

      expect(scrubbed.tags).to include(ssn: "[FILTERED]", search: "[FILTERED]", feature: "tax_portal")
      expect(scrubbed.tags[:process_role]).to eq(ProcessRole.current)
      expect(scrubbed.extra).to eq(
        filename: "[FILTERED]", client_display_name: "[FILTERED]", q: "[FILTERED]", tax_return_id: 17
      )
      expect(scrubbed.contexts[:portal]).to eq(checksum_sha256: "[FILTERED]", filing_status: "[FILTERED]", stage: "review")
    end

    it "masks Tax keys' numbers and raw string or array bodies on Tax requests" do
      url = "https://api.example.test/api/v1/tax_portal/returns/1"
      [
        [ { "balance_due_cents" => 450_050, "dependents" => 3, "other_income" => 12_000, "tax_year" => 2025, "title" => "Jane Doe" },
          { "balance_due_cents" => "[FILTERED]", "dependents" => "[FILTERED]", "other_income" => "[FILTERED]", "tax_year" => 2025, "title" => "[FILTERED]" } ],
        [ "{\"title\":\"Jane Doe 1040\"}", "[FILTERED]" ],
        [ [ "Jane Doe", { "q" => "Smith", "page" => 2 }, 7 ], [ "[FILTERED]", { "q" => "[FILTERED]", "page" => 2 }, 7 ] ]
      ].each do |body, expected|
        event = build_error_event(exception: RuntimeError.new("Boom"))
        event.rack_env = Rack::MockRequest.env_for(url)
        event.request.data = body

        expect(described_class.before_send(event).request.data).to eq(expected)
      end
    end

    it "masks every string in Tax Practice and Tax Client Portal request bodies" do
      %w[/api/v1/tax_portal/returns/7/documents /api/v1/tax_practice/clients].each do |path|
        event = build_error_event(exception: RuntimeError.new("Boom"))
        event.rack_env = Rack::MockRequest.env_for("https://api.example.test#{path}")
        event.request.data = { "title" => "Jane Doe 1040", "nested" => { "label" => "Smith" }, "count" => 2 }

        scrubbed = described_class.before_send(event)

        expect(scrubbed.request.data).to eq("title" => "[FILTERED]", "nested" => { "label" => "[FILTERED]" }, "count" => 2)
      end

      event = build_error_event(exception: RuntimeError.new("Boom"))
      event.rack_env = Rack::MockRequest.env_for("https://api.example.test/api/v1/pay_periods")
      event.request.data = { "title" => "Biweekly" }
      expect(described_class.before_send(event).request.data).to eq("title" => "Biweekly")
    end

    it "keeps trace and span IDs only at their exact lengths" do
      event = build_error_event(exception: RuntimeError.new("Boom"))
      event.contexts = { trace: { trace_id: "abcdefabcdefabcd", span_id: "0123456789abcdef0123456789abcdef" } }

      scrubbed = described_class.before_send(event)

      expect(scrubbed.contexts[:trace]).to include(span_id: "[REDACTED]")
      expect(scrubbed.contexts[:trace][:trace_id]).to eq("abcdefabcdefabcd")
    end

    it "still sends an event whose message holds invalid UTF-8" do
      error = RuntimeError.new("SSN 123-45-6789 \xFF\xFE".b)
      event = build_error_event(exception: error, message: "digest \xFF 123.45.6789".b)

      scrubbed = described_class.before_send(event)

      expect(scrubbed).not_to be_nil
      # sentry-ruby may already have replaced the bytes; either way the SSN goes.
      expect(scrubbed.exception.values.first.value).to start_with("SSN [REDACTED] ")
      expect(scrubbed.exception.values.first.value).not_to include("123-45-6789")
      expect(scrubbed.message).to eq("digest ? [REDACTED]")
    end

    it "redacts a quoted value left open by first-line truncation" do
      error = ActiveRecord::StatementInvalid.new(
        "PG::InvalidTextRepresentation: ERROR:  invalid input syntax for type integer: \"Jane Doe\n123 Main St\""
      )
      event = build_error_event(exception: error)

      value = described_class.before_send(event, { exception: error }).exception.values.first.value

      expect(value).to start_with("PG::InvalidTextRepresentation: ERROR:  invalid input syntax for type integer: \"[REDACTED]\"")
      expect(value).not_to include("Jane", "Main")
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
      expect(scrubbed.data[:url]).to eq("https://api.example.test/hook?token=[REDACTED]&ein=[REDACTED]")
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
