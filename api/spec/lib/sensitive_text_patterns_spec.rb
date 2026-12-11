# frozen_string_literal: true

require "rails_helper"

RSpec.describe SensitiveTextPatterns do
  describe "Postgres value redaction" do
    it "redacts a quoted value left open when a database error is cut to its first line" do
      raw = "PG::InvalidTextRepresentation: ERROR:  invalid input syntax for type integer: \"Jane Doe\n123 Main St\""

      expect(described_class.redact_db_values(described_class.first_line(raw), "[R]")).to eq(
        "PG::InvalidTextRepresentation: ERROR:  invalid input syntax for type integer: \"[R]\""
      )
      expect(described_class.redact_db_values("ERROR:  syntax error at or near \"Jane", "[R]")).to eq(
        "ERROR:  syntax error at or near \"[R]\""
      )
      expect(described_class.redact_db_values("ERROR:  value \"Jane is out of range", "[R]")).to eq(
        "ERROR:  value \"[R]\""
      )
    end

    it "keeps quoted identifiers after constraint, column, relation and similar words" do
      line = "ERROR:  null value in column \"name\" of relation \"tax_clients\" violates not-null constraint \"nn\""

      expect(described_class.redact_db_values(line, "[R]")).to eq(line)
    end

    {
      "functional unique index" =>
        [ "DETAIL:  Key (company_id, lower(btrim((name)::text)))=(42, jane doe) already exists.",
          "DETAIL:  Key (company_id, lower(btrim((name)::text)))=([R]) already exists." ],
      "value with parentheses" =>
        [ "DETAIL:  Key (email, full_name)=(jane@example.test, Jane (Jo) Doe) already exists.",
          "DETAIL:  Key (email, full_name)=([R]) already exists." ],
      "multi-line key value" =>
        [ "DETAIL:  Key (address)=(1 Main St\nApt 4B) already exists.\n: INSERT INTO x",
          "DETAIL:  Key (address)=([R]) already exists.\n: INSERT INTO x" ],
      "foreign key" =>
        [ "DETAIL:  Key (tax_client_id)=(42) is not present in table \"tax_clients\".",
          "DETAIL:  Key (tax_client_id)=([R]) is not present in table \"tax_clients\"." ],
      "truncated key value" =>
        [ "DETAIL:  Key (name)=(Jane Do", "DETAIL:  Key (name)=([R]" ],
      "multi-line failing row with inner parentheses" =>
        [ "DETAIL:  Failing row contains (7, Jane (Jo) Doe, 123 Main St\nApt 4B).\n: INSERT INTO \"tax_clients\"",
          "DETAIL:  Failing row contains ([R]).\n: INSERT INTO \"tax_clients\"" ],
      "failing row followed by HINT" =>
        [ "DETAIL:  Failing row contains (7, Jane Doe).\nHINT:  check it",
          "DETAIL:  Failing row contains ([R]).\nHINT:  check it" ],
      "truncated failing row" =>
        [ "DETAIL:  Failing row contains (7, Jane Doe, 123 Ma", "DETAIL:  Failing row contains ([R]" ]
    }.each do |label, (raw, expected)|
      it "redacts a #{label}" do
        expect(described_class.redact_db_details(raw, "[R]")).to eq(expected)
      end
    end
  end

  it "skips only all-year runs among grouped numbers" do
    expect(described_class.redact_text("Tax years 2024 2025 2026", "[R]")).to eq("Tax years 2024 2025 2026")
    expect(described_class.redact_text("2024 2025 2026 9999", "[R]")).to eq("[R]")
    expect(described_class.redact_text("9999 2024 2025 2026", "[R]")).to eq("[R]")
  end

  it "replaces invalid UTF-8 instead of raising" do
    binary = "SSN 123-45-6789 \xFF\xFE".b

    expect(described_class.redact_text(binary, "[R]")).to eq("SSN [R] ??")
    expect(described_class.redact_db_details("Key (a)=(\xFF) already exists.".b, "[R]")).to eq("Key (a)=([R]) already exists.")
  end

  it "uses the same text pattern sources as web/src/lib/sentry.ts" do
    frontend = Rails.root.join("../web/src/lib/sentry.ts").read
    %w[
      EMAIL_PATTERN AUTH_SCHEME_PATTERN KEY_VALUE_SECRET_PATTERN JWT_PATTERN TOKEN_PREFIX_PATTERN
      HEX_TOKEN_PATTERN BASE64URL_TOKEN_PATTERN DOCUMENT_FILENAME_PATTERN URL_ENCODED_SSN_PATTERN
      SSN_PATTERN EIN_PATTERN GROUPED_ACCOUNT_PATTERN PHONE_PATTERN LONG_DIGIT_PATTERN
    ].each do |name|
      match = frontend.match(%r{^const #{name} =\s*/(.*)/g([a-z]*);$})
      ruby = described_class.const_get(name)

      expect(match).not_to be_nil, "#{name} is missing from sentry.ts"
      expect(match[1]).to eq(ruby.source), "#{name} differs between Ruby and sentry.ts"
      expect(match[2].include?("i")).to eq(ruby.casefold?), "#{name} case flag differs"
    end
  end

  describe "time on 50 KB adversarial inputs" do
    # Quadratic patterns took seconds on these (7 s for the year run, 4.8 s for
    # quoted values); linear ones take tens of milliseconds. The budget leaves
    # room for slow CI machines.
    budget_seconds = 0.2
    {
      "year run" => "2024 ",
      "quoted values" => "\"a\" ",
      "open Key details" => "Key (",
      "open Key values" => "Key (a)=(",
      "open failing rows" => "Failing row contains (",
      "capitalized words" => "A ",
      "dotted run" => "a.",
      "dashed JWT prefixes" => "eyJ-",
      "at signs" => "a@",
      "dashed hex" => "ab12-",
      "four-digit groups" => "1234 ",
      "mixed-case run" => "aB3",
      "colon quotes" => ": \"",
      "password keys" => "password ",
      "URL-ish run" => "a.a/"
    }.each do |label, unit|
      it "handles #{label} within the budget on every outbound path" do
        text = unit * (50_000 / unit.size)

        [
          -> { CornerstoneSentry.redact_string(text) },
          -> { CornerstoneSentry.redact_db_message(text) },
          -> { ErrorAlertScrubber.scrub(text, db_error: true) },
          -> { ErrorAlertScrubber.scrub(text) }
        ].each do |call|
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          call.call
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          expect(elapsed).to be < budget_seconds
        end
      end
    end
  end
end
