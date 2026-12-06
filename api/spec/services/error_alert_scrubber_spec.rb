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
  end
end
