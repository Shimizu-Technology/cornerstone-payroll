# frozen_string_literal: true

require "rails_helper"

RSpec.describe ErrorAlertScrubber do
  describe ".scrub" do
    [
      [ "hyphenated SSN", "Failed validating 123-45-6789 on form", "[REDACTED_SSN]", [ "123-45-6789" ] ],
      [ "spaced SSN", "Duplicate value 123 45 6789 rejected", "[REDACTED_SSN]", [ "123 45 6789" ] ],
      [ "unformatted 9-digit SSN", "Tax ID 123456789 invalid", "[REDACTED_NUMBER]", [ "123456789" ] ],
      [ "hyphenated EIN", "Employer 12-3456789 missing filing", "[REDACTED_EIN]", [ "12-3456789" ] ],
      [ "routing and bank account", "ACH error routing 021000021 acct 001234567890", "[REDACTED_NUMBER]", [ "021000021", "001234567890" ] ],
      [ "grouped card or account digits", "Card 1234 5678 9012 3456 declined", "[REDACTED_NUMBER]", [ "1234 5678 9012 3456" ] ],
      [ "email address", "Invite failed for jane.doe+payroll@example.test", "[REDACTED_EMAIL]", [ "jane.doe+payroll@example.test" ] ],
      [ "parenthesized phone", "SMS error for (671) 555-1234", "[REDACTED_PHONE]", [ "(671) 555-1234" ] ],
      [ "international phone", "Dial failed +1-671-555-1234", "[REDACTED_PHONE]", [ "+1-671-555-1234" ] ],
      [ "Bearer token", "Upstream 401 Bearer superSecretTokenValue12345", "[REDACTED_TOKEN]", [ "superSecretTokenValue12345" ] ],
      [ "JWT", "Bad JWT eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTYifQ.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c", "[REDACTED_TOKEN]", [ "eyJhbGciOiJIUzI1NiJ9" ] ],
      [ "vendor API keys", "Rejected sk_test_abcdef123456 and re_9876543210abcd and AKIAIOSFODNN7EXAMPLE", "[REDACTED_TOKEN]", [ "sk_test_abcdef123456", "re_9876543210abcd", "AKIAIOSFODNN7EXAMPLE" ] ],
      [ "key-value secrets", "Config error password=hunter2 token=abc123xyz ssn=123-45-6789", "[REDACTED_SECRET]", [ "hunter2", "abc123xyz", "123-45-6789" ] ],
      [ "URI credentials and query", "Failed connecting to postgres://admin:s3cr3t@db.example.test/app and https://api.example.test/hook?token=abc&sig=123", "[REDACTED_AUTH]", [ "admin:s3cr3t", "token=abc" ] ],
      [ "long hex token", "Digest deadbeef0123456789abcdef1234 failed", "[REDACTED_TOKEN]", [ "deadbeef0123456789abcdef1234" ] ],
      [ "6+ digit run", "Reference 123456 and 987654321012 failed", "[REDACTED_NUMBER]", [ "123456", "987654321012" ] ],
      [ "JSON-style quoted secrets", %(Payload {"password":"hunter2 pass","token":"tok-abc"} rejected), "[REDACTED_SECRET]", [ "hunter2", "pass", "tok-abc" ] ],
      [ "single-quoted secret value", "Config password='two words' failed", "[REDACTED_SECRET]", [ "two words" ] ],
      [ "quoted secret with escaped quotes", %(Payload {"password":"alpha\\"bravo\\"charlie"} rejected), "[REDACTED_SECRET]", [ "alpha", "bravo", "charlie" ] ],
      [ "Authorization header with Bearer", "Header Authorization: Bearer abcdefghijklmnop sent", "[REDACTED_TOKEN]", [ "abcdefghijklmnop" ] ]
    ].each do |label, input, expected_marker, forbidden_values|
      it "scrubs #{label}" do
        scrubbed = described_class.scrub(input)
        expect(scrubbed).to include(expected_marker)
        forbidden_values.each do |secret|
          expect(scrubbed).not_to include(secret)
        end
      end
    end

    it "keeps short technical diagnostics readable while collapsing newlines and truncating" do
      raw = "PG::ConnectionBad:\nconnection to server on port 5432 failed with status 503\t" + ("x" * 400)
      scrubbed = described_class.scrub(raw, max_length: 120)

      expect(scrubbed).to include("PG::ConnectionBad: connection to server on port 5432 failed with status 503")
      expect(scrubbed).not_to include("\n", "\t")
      expect(scrubbed.length).to eq(120)
      expect(scrubbed).to end_with("...")
    end

    describe "patterns shared with the Sentry initializer (SensitiveTextPatterns)" do
      token = "3a7bd3e2360a3d29eea436fcfb7e44c735d117c42d1c1835420b6b9942dd4f1b"

      [
        [ "dotted SSN", "Duplicate SSN 123.45.6789 rejected", "[REDACTED_SSN]", [ "123.45.6789" ] ],
        [ "4-4-4 account number", "ACH account 1234 5678 9012 rejected", "[REDACTED_NUMBER]", [ "1234 5678 9012" ] ],
        [ "letter-prefixed 4-4-4 account number", "acct1234-5678-9012 rejected", "[REDACTED_NUMBER]", [ "1234-5678-9012" ] ],
        [ "Tax Client Portal invite token", "Invite #{token} expired", "[REDACTED_TOKEN]", [ token ] ],
        [ "underscore-prefixed SHA-256 digest", "digest_#{token} mismatch", "[REDACTED_TOKEN]", [ token ] ],
        [ "urlsafe token", "Session aZ3_kQ9-mP2xL7vR4tY8wE1uI6oN5bC0dF missing", "[REDACTED_TOKEN]", [ "aZ3_kQ9-mP2xL7vR4tY8wE1uI6oN5bC0dF" ] ],
        [ "tax document file name", "Scan failed for Smith_2025_W-2.pdf", "[REDACTED_FILE].pdf", [ "Smith_2025_W-2" ] ],
        [ "DETAIL key values", "DETAIL:  Key (email, full_name)=(jane, Jane Doe) already exists.", "Key (email, full_name)=([REDACTED_VALUE])", [ "Jane Doe" ] ],
        [ "failing row values", "DETAIL:  Failing row contains (7, Jane Doe, single).", "Failing row contains ([REDACTED_VALUE])", [ "Jane Doe", "single" ] ]
      ].each do |label, input, expected_marker, forbidden_values|
        it "scrubs #{label}" do
          scrubbed = described_class.scrub(input)
          expect(scrubbed).to include(expected_marker)
          forbidden_values.each { |value| expect(scrubbed).not_to include(value) }
        end
      end

      it "removes every value the shared database vectors redact" do
        vectors = JSON.parse(Rails.root.join("spec/fixtures/files/sentry_redaction_vectors.json").read)

        vectors.fetch("database").each do |vector|
          scrubbed = described_class.scrub(vector.fetch("input"), db_error: vector.fetch("kind") == "db_message")

          vector.fetch("leaks").each do |value|
            expect(scrubbed).not_to include(value), "#{vector.fetch('input').inspect} leaked #{value.inspect}: #{scrubbed.inspect}"
          end
        end
      end

      it "redacts standard Base64 secrets that hold + / or =" do
        scrubbed = described_class.scrub("Upstream rejected tokenvalue+12345abcdefg== twice")

        expect(scrubbed).to eq("Upstream rejected [REDACTED_TOKEN] twice")
      end

      it "removes every value the shared Sentry vectors redact" do
        vectors = JSON.parse(Rails.root.join("spec/fixtures/files/sentry_redaction_vectors.json").read)

        vectors.fetch("redacted").each do |vector|
          fragments = vector.fetch("expected").split("[REDACTED]", -1).map { |fragment| Regexp.escape(fragment) }
          sensitive_values = vector.fetch("input").match(/\A#{fragments.join('(.+?)')}\z/).captures
          scrubbed = described_class.scrub(vector.fetch("input"))

          sensitive_values.each do |value|
            expect(scrubbed).not_to include(value), "#{vector.fetch('input').inspect} leaked #{value.inspect}: #{scrubbed.inspect}"
          end
        end
      end

      it "redacts quoted input values in a database error and keeps only its first line" do
        raw = "PG::InvalidTextRepresentation: ERROR:  invalid input syntax for type integer: \"Jane Doe\"\n" \
              "LINE 1: SELECT \"tax_clients\".* FROM \"tax_clients\" WHERE \"tax_clients\".\"id\" = 'Jane Doe'"

        expect(described_class.scrub(raw, db_error: true)).to eq(
          "PG::InvalidTextRepresentation: ERROR: invalid input syntax for type integer: \"[REDACTED_VALUE]\""
        )
      end

      {
        "PG::StringDataRightTruncation: ERROR:  value too long for type character varying(255)" =>
          "PG::StringDataRightTruncation: ERROR: value too long for type character varying(255)",
        "PG::NumericValueOutOfRange: ERROR:  value \"4500.25\" is out of range for type smallint" =>
          "PG::NumericValueOutOfRange: ERROR: value \"[REDACTED_VALUE]\" is out of range for type smallint",
        "PG::UniqueViolation: ERROR:  duplicate key value violates unique constraint \"index_tax_clients_on_name\"\n" \
          "DETAIL:  Key (name)=(Jane Doe) already exists." =>
          "PG::UniqueViolation: ERROR: duplicate key value violates unique constraint \"index_tax_clients_on_name\"",
        "PG::CheckViolation: ERROR:  new row for relation \"tax_returns\" violates check constraint \"chk_year\"\n" \
          "DETAIL:  Failing row contains (7, Jane Doe, 1899)." =>
          "PG::CheckViolation: ERROR: new row for relation \"tax_returns\" violates check constraint \"chk_year\""
      }.each do |raw, expected|
        it "scrubs database error #{raw.lines.first.strip.inspect}" do
          expect(described_class.scrub(raw, db_error: true)).to eq(expected)
        end
      end

      [
        [ "URL-encoded SSN", "Lookup 123%2D45%2D6789 failed", "[REDACTED_SSN]", [ "123%2D45%2D6789" ] ],
        [ "plus-separated SSN", "Lookup 123+45+6789 failed", "[REDACTED_SSN]", [ "123+45+6789" ] ],
        [ "file name with parentheses", "Scan failed for Jane_Doe_W2_(1).pdf", "[REDACTED_FILE].pdf", [ "Jane_Doe" ] ],
        [ "file name with spaces", "Scan failed for Smith W-2 (final).pdf", "[REDACTED_FILE].pdf", [ "Smith", "final" ] ],
        [ "email on a .zip domain", "Invite to jane.doe@example.zip bounced", "[REDACTED_EMAIL]", [ "jane.doe" ] ],
        [ "URL fragment", "Redirect to https://payroll.example.test/activate#token=abc123 failed", "#[REDACTED_FRAGMENT]", [ "abc123" ] ],
        [ "0x-prefixed digest", "digest 0x3a7bd3e2360a3d29eea436fcfb7e44c735d117c42d1c1835420b6b9942dd4f1b", "[REDACTED_TOKEN]", [ "3a7bd3e2" ] ],
        [ "multi-line failing row", "DETAIL:  Failing row contains (7, Jane (Jo) Doe, 1 Main St\nApt 4B).", "Failing row contains ([REDACTED_VALUE])", [ "Jane", "Apt 4B" ] ],
        [ "functional index key", "DETAIL:  Key (company_id, lower(btrim((name)::text)))=(42, jane doe) already exists.", "=([REDACTED_VALUE])", [ "jane doe" ] ]
      ].each do |label, input, expected_marker, forbidden_values|
        it "scrubs #{label}" do
          scrubbed = described_class.scrub(input)
          expect(scrubbed).to include(expected_marker)
          forbidden_values.each { |value| expect(scrubbed).not_to include(value) }
        end
      end

      it "keeps runs of years and real class names readable" do
        [
          "Tax years 2024 2025 2026 were filed",
          "EmployeeW4AssistedSessionsController#create failed in YearEndBox12ClassificationsController"
        ].each { |text| expect(described_class.scrub(text)).to eq(text) }
        expect(described_class.scrub("account 2024 2025 2026 9999")).to eq("account [REDACTED_NUMBER]")
      end

      it "redacts an open quoted value in a truncated database error" do
        raw = "PG::InvalidTextRepresentation: ERROR:  invalid input syntax for type integer: \"Jane Doe\n123 Main St\""

        expect(described_class.scrub(raw, db_error: true)).to eq(
          "PG::InvalidTextRepresentation: ERROR: invalid input syntax for type integer: \"[REDACTED_VALUE]\""
        )
      end

      it "leaves quoted text alone for non-database errors" do
        message = "Couldn't find TaxReturn with \"status\" ready"

        expect(described_class.scrub(message)).to eq(message)
      end

      [
        "Gross pay 2,500.00 and net pay 1980.75 for period 2026-12-01",
        "Refund 1234.56 due 2027-04-15",
        "Document 17 for return 2025 is still scanning",
        "Unsupported file type: pdf",
        "tax_portal_invitations_redeem_controller_action_name"
      ].each do |ordinary|
        it "leaves ordinary text #{ordinary.inspect} unchanged" do
          expect(described_class.scrub(ordinary)).to eq(ordinary)
        end
      end
    end
  end
end
