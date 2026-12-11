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

  describe "parity with web/src/lib/sentry.ts" do
    frontend = Rails.root.join("../web/src/lib/sentry.ts").read
    backend_only = ->(name) { name.start_with?("PG_") }
    shared_names = described_class.constants.map(&:to_s).select do |name|
      described_class.const_get(name).is_a?(Regexp) && !backend_only.call(name)
    end

    it "shares a non-empty pattern list that includes YEAR_RUN_PATTERN" do
      expect(shared_names).to include("YEAR_RUN_PATTERN", "DOCUMENT_EXTENSION_PATTERN", *described_class::REDACTION_ORDER)
    end

    it "defines every shared Ruby pattern in sentry.ts with the same source and case flag" do
      shared_names.each do |name|
        ruby = described_class.const_get(name)
        match = frontend.match(%r{^const #{name} =\s*/(.*)/([a-z]*);$})

        expect(match).not_to be_nil, "#{name} is missing from sentry.ts"
        # Ruby anchors the whole string with \A and \z where JS uses ^ and $.
        ruby_source = ruby.source.sub(/\A\\A/, "^").sub(/\\z\z/, "$")
        expect(match[1]).to eq(ruby_source), "#{name} source differs between Ruby and sentry.ts"
        expect(match[2].chars.include?("i")).to eq(ruby.casefold?), "#{name} case flag differs"
        expect(match[2].chars.include?("u")).to eq(ruby_source.include?("\\p{")), "#{name} needs the u flag exactly when it uses \\p{...}"
        expect(match[2].chars - %w[g i u]).to be_empty, "#{name} has a flag Ruby can't match"
      end
    end

    it "defines no shared-looking pattern in sentry.ts that Ruby lacks" do
      frontend_block = frontend[/^\/\/ Keep these text patterns.*?\n\n/m]
      frontend_names = frontend_block.scan(/^const ([A-Z0-9_]+_PATTERN) =/).flatten

      expect(frontend_names).to match_array(shared_names)
    end

    it "applies the patterns in the same order" do
      order_block = frontend[/^export const REDACTION_ORDER = \[(.*?)^\] as const;/m, 1]
      frontend_order = order_block.scan(/\['([A-Z0-9_]+)', \1\]/).flatten

      expect(frontend_order).to eq(described_class::REDACTION_ORDER)
    end

    it "lists the same Tax Practice and Tax Client Portal keys" do
      keys_block = frontend[/^export const TAX_SENSITIVE_KEYS = \[(.*?)^\] as const;/m, 1]

      expect(keys_block.scan(/'([a-z0-9_]+)'/).flatten).to eq(CornerstoneSentry::TAX_SENSITIVE_KEYS)
    end
  end

  describe "time on 50 KB adversarial inputs" do
    # Quadratic patterns took seconds on these (7 s for the year run, 4.8 s for
    # quoted values); linear ones take tens of milliseconds. The budget leaves
    # room for slow CI machines, and the best of three runs keeps a busy
    # machine's pauses from failing a linear pattern.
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
      "URL-ish run" => "a.a/",
      "dotted words with an extension" => "A.a ",
      "lower-case words" => "jane doe ",
      "accented words before an extension" => "José.pdf María ",
      "open value quotes" => "value \"",
      "existing keys" => "existing key (a)=(",
      "phone parentheses" => "+1(671)"
    }.each do |label, unit|
      it "handles #{label} within the budget on every outbound path" do
        text = unit * (50_000 / unit.size)

        [
          -> { CornerstoneSentry.redact_string(text) },
          -> { CornerstoneSentry.redact_db_message(text) },
          -> { ErrorAlertScrubber.scrub(text, db_error: true) },
          -> { ErrorAlertScrubber.scrub(text) }
        ].each do |call|
          elapsed = Array.new(3) do
            started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            call.call
            Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
          end.min

          expect(elapsed).to be < budget_seconds
        end
      end
    end
  end
end
