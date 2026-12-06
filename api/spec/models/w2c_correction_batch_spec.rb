# frozen_string_literal: true

require "rails_helper"

RSpec.describe W2cCorrectionBatch, type: :model do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:employee) { create(:employee, company: company, first_name: "Ana", last_name: "Reyes") }

  around { |example| travel_to(Time.utc(2026, 12, 10, 2, 0, 0)) { example.run } }

  def build_batch(**attrs)
    described_class.new({ company: company, tax_year: 2025, sequence_number: 1, target_agencies: %w[ssa drt] }.merge(attrs))
  end

  def item_for(batch, **attrs)
    W2cCorrectionItem.new({
      company: company, w2c_correction_batch: batch, employee: employee,
      before_ssn: "123456789", before_values: w2c_values, after_values: w2c_values("social_security_wages" => "51000.00")
    }.merge(attrs))
  end

  describe W2c::Fields do
    it "normalizes money to 2-decimal strings, drops zero Box 12 codes, and sorts Box 14b codes" do
      values = described_class.normalize(
        "first_name" => " Ana  ", "last_name" => "Reyes", "social_security_wages" => 1234.5,
        "box12" => [ { "code" => "d", "amount" => "10" }, { "code" => "AA", "amount" => "0" } ],
        "box14b" => [ "201", "103" ]
      )
      expect(values).to include("first_name" => "Ana", "social_security_wages" => "1234.50", "medicare_wages_tips" => "0.00",
        "box12" => { "D" => "10.00" }, "box14b" => %w[103 201])
      expect(values["box13"]).to eq("statutory_employee" => false, "retirement_plan" => false, "third_party_sick_pay" => false)
    end

    it "validates comma grouping before parsing money" do
      expect(described_class.parse_money("1,000.00", "social_security_wages")).to eq(BigDecimal("1000"))
      expect(described_class.parse_money("1000.00", "social_security_wages")).to eq(BigDecimal("1000"))
      expect(described_class.parse_money("12,345,678.90", "social_security_wages")).to eq(BigDecimal("12345678.90"))
      [ "100,00", "1,00.00", ",100", "1000,000.00", "1,0000" ].each do |text|
        expect { described_class.parse_money(text, "social_security_wages") }.to raise_error(W2c::Fields::InvalidValue, /commas only between thousands/), text
      end
    end

    it "rejects duplicate Box 12 codes before discarding zero amounts" do
      expect { described_class.normalize("box12" => [ { "code" => "D", "amount" => "0" }, { "code" => "d", "amount" => "10" } ]) }
        .to raise_error(W2c::Fields::InvalidValue, /code D is listed twice/)
      expect { described_class.normalize("box12" => { "dd" => "0.00", "DD" => "5.00" }) }
        .to raise_error(W2c::Fields::InvalidValue, /code DD is listed twice/)
    end

    it "rejects SSN-shaped names without echoing them and keeps partial adjustments at leaf level" do
      [ "123-45-6789", "123 45 6789", "123456789", "Ana 123-45-6789", "SSN was 123456789", "x123456789y" ].each do |text|
        expect { described_class.normalize("suffix" => text) }.to raise_error(W2c::Fields::InvalidValue) { |error|
          expect(error.message).to eq("Suffix cannot contain an SSN")
        }
      end
      expect { described_class.normalize("box12" => { "123-45-6789" => "1" }) }.to raise_error(W2c::Fields::InvalidValue) { |error|
        expect(error.message).not_to include("6789")
      }
      expect(described_class.normalize("last_name" => "Reyes 3rd", "first_name" => "Ana")["last_name"]).to eq("Reyes 3rd")
      expect(described_class.normalize_partial("box12" => { "w" => "0" }, "box13" => { "retirement_plan" => "true" }))
        .to eq("box12" => { "W" => "0.00" }, "box13" => { "retirement_plan" => true })
      expect(described_class.contains_ssn?({ "a" => [ { "Employee_SSN" => 1 } ] })).to be(true)
      expect(described_class.box_values_contain_ssn?({ "social_security_wages" => "123456789.00", "box13" => { "retirement_plan" => true } })).to be(false)
      expect(described_class.contains_ssn?({ "confirmation_number" => "123456789.00" })).to be(true)
      expect(described_class.contains_ssn?({ "notes" => { "deep" => [ "SSN was 123456789" ] } })).to be(true)
      expect(described_class.contains_ssn?({ "123-45-6789" => "x" })).to be(true)
      expect(described_class.ssn_text?("Receipt 1234567890 and 12345678")).to be(false)
    end

    it "rejects SSN keys, unknown fields, sub-cent money, negative money, and bad codes" do
      expect { described_class.normalize("ssn" => "123456789") }.to raise_error(W2c::Fields::InvalidValue, /SSN/)
      expect { described_class.normalize("box99" => "1") }.to raise_error(W2c::Fields::InvalidValue, /Unknown/)
      expect { described_class.normalize("social_security_wages" => "1.005") }.to raise_error(W2c::Fields::InvalidValue, /two decimals/)
      expect { described_class.normalize("social_security_wages" => "-1.00") }.to raise_error(W2c::Fields::InvalidValue, /negative/)
      expect { described_class.normalize("box12" => { "D1" => "1" }) }.to raise_error(W2c::Fields::InvalidValue, /Box 12/)
      expect { described_class.normalize("box14b" => %w[101 102 103]) }.to raise_error(W2c::Fields::InvalidValue, /at most 2/)
    end

    it "computes exact signed deltas with BigDecimal for money and Box 12 codes" do
      before = described_class.normalize(w2c_values("social_security_wages" => "0.10", "box12" => { "D" => "0.20", "AA" => "5.00" }))
      after = described_class.normalize(w2c_values("social_security_wages" => "0.30", "box12" => { "D" => "0.10", "W" => "1.00" }))
      delta = described_class.delta(before, after)
      expect(delta["social_security_wages"]).to eq("0.20")
      expect(delta["box12"]).to eq("AA" => "-5.00", "D" => "-0.10", "W" => "1.00")
      expect(delta["changed_fields"]).to eq(%w[social_security_wages box12])
    end
  end

  describe "items" do
    let(:batch) { build_batch.tap(&:save!) }

    it "encrypts SSNs at rest, masks them, and keeps them out of serialized JSON and box values" do
      item = item_for(batch, after_ssn: "987654321")
      item.save!
      raw = W2cCorrectionItem.connection.select_one("SELECT before_ssn, after_ssn, before_values::text AS bv FROM w2c_correction_items WHERE id = #{item.id}")
      expect(raw["before_ssn"]).not_to include("123456789")
      expect(raw["after_ssn"]).not_to include("987654321")
      expect(raw["bv"]).not_to include("123456789")
      expect(item.reload.before_ssn).to eq("123456789")
      expect(item.before_ssn_masked).to eq("XXX-XX-6789")
      expect(item.after_ssn_masked).to eq("XXX-XX-4321")
      expect(item.as_json.keys).not_to include("before_ssn", "after_ssn")
      expect(item.inspect).not_to include("123456789")
      expect(item).to have_attributes(touches_federal_fica: true, touches_guam_withholding: false)
    end

    it "sets touches_guam_withholding only for Boxes 1-2 and federal FICA for SSN, name, Boxes 3-7, 11, 12, 13, 14b" do
      guam = item_for(batch, after_values: w2c_values("guam_income_tax_withheld" => "4100.00"))
      guam.save!
      expect(guam).to have_attributes(touches_guam_withholding: true, touches_federal_fica: false)
      guam.destroy!

      { "last_name" => "Reyes-Cruz", "nonqualified_plans" => "10.00", "box12" => { "D" => "1.00" },
        "box13" => { "statutory_employee" => true }, "box14b" => [ "101" ] }.each do |field, value|
        item = item_for(batch, after_values: w2c_values(field => value))
        expect(item.save).to be(true), item.errors.full_messages.inspect
        expect(item.touches_federal_fica).to be(true), field
        item.destroy!
      end

      ssn_only = item_for(batch, after_values: w2c_values, after_ssn: "123456780")
      ssn_only.save!
      expect(ssn_only).to have_attributes(touches_federal_fica: true, touches_guam_withholding: false, ssn_changed?: true)
    end

    it "refuses a no-op correction and requires the previously reported SSN and names" do
      noop = item_for(batch, after_values: w2c_values, after_ssn: "123-45-6789")
      expect(noop).not_to be_valid
      expect(noop.errors.full_messages.join).to include("changes nothing")

      missing = item_for(batch, before_ssn: nil, before_values: w2c_values("first_name" => ""))
      expect(missing).not_to be_valid
      expect(missing.errors.full_messages.join(" ")).to include("Before ssn is required", "first name")
    end

    it "rejects plaintext SSNs and SSN keys at the database even when validations are bypassed" do
      item = item_for(batch).tap(&:save!)
      expect do
        W2cCorrectionItem.transaction(requires_new: true) do
          ActiveRecord::Encryption.without_encryption { item.update_column(:before_ssn, "123-45-6789") }
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /w2c_items_ssn_ciphertext_check/)
      expect do
        W2cCorrectionItem.transaction(requires_new: true) { item.update_column(:after_values, { "ssn" => "123456789" }) }
      end.to raise_error(ActiveRecord::StatementInvalid, /w2c_items_values_no_ssn_keys_check/)
    end

    it "rejects nested SSN keys and SSN-shaped strings in JSONB and free text with single SQL statements" do
      item = item_for(batch).tap(&:save!)
      sql = ->(statement) { W2cCorrectionItem.transaction(requires_new: true) { W2cCorrectionItem.connection.execute(statement) } }
      {
        %(UPDATE w2c_correction_items SET after_values = '{"box12": {"x": {"Before_SSN": "1"}}}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_keys_check/,
        %(UPDATE w2c_correction_items SET delta_values = '{"changed_fields": [{"social_security_number": 1}]}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_keys_check/,
        %(UPDATE w2c_correction_items SET before_values = '{"first_name": "123-45-6789"}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_items SET after_values = '{"box14b": ["123456789"]}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_items SET correction_reason = 'SSN 123 45 6789' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET baseline_adjustments = '[{"values": {"nested": {"tin": "x"}}}]' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_keys_check/,
        %(UPDATE w2c_correction_batches SET baseline_adjustments = '[{"reason": "was 123-45-6789"}]' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET drt_sibling_tracking = '{"notes": "123456789"}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET reason_summary = 'Fix 123-45-6789' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET reason_summary = 'SSN was 123456789' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET drt_sibling_tracking = '{"reference": "SSN was 123456789"}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_items SET correction_reason = 'SSN was 123456789' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_items SET before_values = '{"first_name": "SSN was 123456789"}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET ssa_external_original_reference = '{"confirmation_number": "123-45-6789"}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET drt_external_original_reference = '{"confirmation_number": "123-45-6789"}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET ssa_external_original_reference = '{"notes": "SSN was 123456789"}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET ssa_external_original_reference = '{"nested": {"ssn": "x"}}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_keys_check/,
        %(UPDATE w2c_correction_batches SET drt_external_original_reference = '{"nested": {"ssn": "x"}}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_keys_check/,
        %(UPDATE w2c_correction_batches SET drt_external_original_reference = '{"123-45-6789": "x"}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_keys_check/
      }.each do |statement, constraint|
        expect { sql.call(statement) }.to raise_error(ActiveRecord::StatementInvalid, constraint), statement
      end
      expect { sql.call(%(UPDATE w2c_correction_batches SET reason_summary = 'Box 3 was 51,000.00 on 2026-12-01' WHERE id = #{batch.id})) }.not_to raise_error
      expect { sql.call(%(UPDATE w2c_correction_items SET after_values = '{"social_security_wages": "123456789.00"}' WHERE id = #{item.id})) }.not_to raise_error
      expect { sql.call(%(UPDATE w2c_correction_batches SET drt_external_original_reference = '{"confirmation_number": "GT-1234567890"}' WHERE id = #{batch.id})) }
        .not_to raise_error
    end

    it "allows a money-shaped nine-digit amount only in money fields and Box 12 amounts, in Ruby and at the database" do
      money = "123456789.00"
      # Ruby: box values exempt only money positions.
      expect(W2c::Fields.box_values_contain_ssn?({ "social_security_wages" => money, "box12" => { "AA" => money } })).to be(false)
      expect(W2c::Fields.box_values_contain_ssn?({ "box12" => { "AA" => "-#{money}" }, "changed_fields" => %w[box12] })).to be(false)
      [ { "first_name" => money }, { "suffix" => money }, { "box14b" => [ money ] }, { "box12" => [ money ] },
        { "social_security_wages" => { "x" => money } }, { "first_name" => { "AA" => money } } ].each do |values|
        expect(W2c::Fields.box_values_contain_ssn?(values)).to be(true), values.to_s
      end
      expect(W2c::Fields.contains_ssn?({ "confirmation_number" => money })).to be(true)
      expect(W2c::Fields.baseline_adjustments_contain_ssn?([ { "values" => { "box12" => { "D" => money } }, "reason" => "x" } ])).to be(false)
      expect(W2c::Fields.baseline_adjustments_contain_ssn?([ { "values" => { "last_name" => money } } ])).to be(true)
      expect(W2c::Fields.baseline_adjustments_contain_ssn?([ { "proof_reference" => money } ])).to be(true)

      # Model validations: free text never gets the money exemption.
      %i[ssa_external_original_reference drt_external_original_reference].each do |attribute|
        %w[confirmation_number provider_label notes].each do |key|
          expect(build_batch(attribute => w2c_external_reference(key => money))).not_to be_valid, "#{attribute}.#{key}"
        end
      end
      expect(build_batch(drt_sibling_tracking: { "reference" => money })).not_to be_valid
      expect(build_batch(shared_baseline_attestation: { "reference_or_note" => money })).not_to be_valid
      expect(build_batch(ssa_original_complete_metadata: { "reference_or_note" => money })).not_to be_valid
      expect(build_batch(baseline_adjustments: [ { "reason" => money } ])).not_to be_valid
      expect(build_batch(reason_summary: money)).not_to be_valid
      expect(item_for(batch, correction_reason: money)).not_to be_valid
      expect(item_for(batch, after_values: w2c_values("social_security_wages" => money))).to be_valid

      # Database: single SQL statements bypassing validations.
      item = item_for(batch).tap(&:save!)
      sql = ->(statement) { W2cCorrectionItem.transaction(requires_new: true) { W2cCorrectionItem.connection.execute(statement) } }
      {
        %(UPDATE w2c_correction_batches SET ssa_external_original_reference = '{"confirmation_number": "#{money}"}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET drt_external_original_reference = '{"notes": "#{money}"}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET drt_sibling_tracking = '{"reference": "#{money}"}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET ssa_original_complete_metadata = '{"reference_or_note": "#{money}"}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET shared_baseline_attestation = '{"reference_or_note": "#{money}"}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET reason_summary = '#{money}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET baseline_adjustments = '[{"proof_reference": "#{money}"}]' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET baseline_adjustments = '[{"values": {"last_name": "#{money}"}}]' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_items SET correction_reason = '#{money}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_items SET before_values = '{"first_name": "#{money}"}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_items SET after_values = '{"suffix": "#{money}"}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_items SET after_values = '{"social_security_wages": ["#{money}"]}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_items SET after_values = '{"box12": [{"AA": "#{money}"}]}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_items SET delta_values = '{"changed_fields": ["#{money}"]}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/
      }.each do |statement, constraint|
        expect { sql.call(statement) }.to raise_error(ActiveRecord::StatementInvalid, constraint), statement
      end
      [
        %(UPDATE w2c_correction_items SET after_values = '{"social_security_wages": "#{money}", "box12": {"AA": "#{money}"}}' WHERE id = #{item.id}),
        %(UPDATE w2c_correction_items SET delta_values = '{"box12": {"AA": "-#{money}"}, "changed_fields": ["box12"]}' WHERE id = #{item.id}),
        %(UPDATE w2c_correction_batches SET baseline_adjustments = '[{"values": {"social_security_wages": "#{money}"}, "reason": "x"}]' WHERE id = #{batch.id})
      ].each { |statement| expect { sql.call(statement) }.not_to raise_error, statement }
    end

    it "keeps the external original digest in SSA Complete metadata even when the hex holds nine digits in a row" do
      digest = "ab123456789cd#{'f' * 51}"
      saved = build_batch(ssa_original_complete_metadata: { "reference_or_note" => "BSO", "external_reference_fingerprint" => digest }).tap(&:save!)
      expect(saved.reload.ssa_original_complete_metadata["external_reference_fingerprint"]).to eq(digest)
      expect(build_batch(ssa_original_complete_metadata: { "external_reference_fingerprint" => "123456789" })).not_to be_valid
      expect do
        described_class.transaction(requires_new: true) do
          saved.update_column(:ssa_original_complete_metadata, { "external_reference_fingerprint" => "123-45-6789" })
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /w2c_batches_no_ssn_text_check/)
    end

    it "exempts money only under valid Box 12 codes and rejects nine-digit JSON numbers, in Ruby and at the database" do
      money = "123456789.00"
      digest = "ab123456789cd#{'f' * 51}"
      expect(W2c::Fields.box_values_contain_ssn?({ "box12" => { "notes" => money } })).to be(true)
      expect(W2c::Fields.box_values_contain_ssn?({ "box12" => { "d" => money } })).to be(true)
      expect(W2c::Fields.box_values_contain_ssn?({ "box12" => { "D" => money } })).to be(false)
      expect(W2c::Fields.box_values_contain_ssn?({ "first_name" => 123_456_789 })).to be(true)
      expect(W2c::Fields.contains_ssn?({ "external_reference_fingerprint" => 123_456_789 })).to be(true)
      expect(W2c::Fields.contains_ssn?({ "nested" => [ -123_456_789.5 ] })).to be(true)
      expect(W2c::Fields.contains_ssn?({ "count" => 12_345_678, "big" => 1_234_567_890 })).to be(false)
      expect(build_batch(ssa_original_complete_metadata: { "external_reference_fingerprint" => 123_456_789 })).not_to be_valid
      expect(build_batch(drt_sibling_tracking: { "reference" => 123_456_789 })).not_to be_valid
      expect(build_batch(shared_baseline_attestation: { "notes" => [ 123_456_789 ] })).not_to be_valid
      expect(build_batch(ssa_external_original_reference: w2c_external_reference("confirmation_number" => 123_456_789))).not_to be_valid
      expect(item_for(batch, after_values: w2c_values.merge("box12" => { "notes" => money }))).not_to be_valid

      item = item_for(batch).tap(&:save!)
      sql = ->(statement) { W2cCorrectionItem.transaction(requires_new: true) { W2cCorrectionItem.connection.execute(statement) } }
      {
        %(UPDATE w2c_correction_items SET before_values = '{"box12": {"notes": "#{money}"}}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_items SET after_values = '{"box12": {"d": "#{money}"}}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_items SET delta_values = '{"first_name": 123456789}' WHERE id = #{item.id}) => /w2c_items_values_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET ssa_original_complete_metadata = '{"external_reference_fingerprint": 123456789}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET ssa_external_original_reference = '{"confirmation_number": 123456789}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET drt_external_original_reference = '{"nested": [-123456789.5]}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET drt_sibling_tracking = '{"reference": 123456789}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET shared_baseline_attestation = '{"notes": [123456789]}' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/,
        %(UPDATE w2c_correction_batches SET baseline_adjustments = '[{"proof_reference": 123456789}]' WHERE id = #{batch.id}) => /w2c_batches_no_ssn_text_check/
      }.each do |statement, constraint|
        expect { sql.call(statement) }.to raise_error(ActiveRecord::StatementInvalid, constraint), statement
      end
      [
        %(UPDATE w2c_correction_items SET before_values = '{"box12": {"D": "#{money}"}}' WHERE id = #{item.id}),
        %(UPDATE w2c_correction_batches SET ssa_original_complete_metadata = '{"external_reference_fingerprint": "#{digest}", "verified_by_id": 12345678}' WHERE id = #{batch.id}),
        %(UPDATE w2c_correction_batches SET drt_sibling_tracking = '{"updated_by_id": 1234567890}' WHERE id = #{batch.id})
      ].each { |statement| expect { sql.call(statement) }.not_to raise_error, statement }
    end

    it "records furnishing method with actor and time together" do
      item = item_for(batch).tap(&:save!)
      item.furnishing_method = "paper_mailed"
      expect(item).not_to be_valid
      item.assign_attributes(furnished_at: Time.current, furnished_by: admin)
      expect(item).to be_valid
    end
  end

  describe "batch validations" do
    it "allows only SSA+DRT, SSA, or DRT targets at the model and database" do
      expect(build_batch(target_agencies: %w[drt ssa])).not_to be_valid
      expect(build_batch(target_agencies: %w[irs])).not_to be_valid
      expect(build_batch(target_agencies: %w[drt])).to be_valid
      batch = build_batch.tap(&:save!)
      expect do
        described_class.transaction(requires_new: true) { batch.update_column(:target_agencies, %w[ssa ssa]) }
      end.to raise_error(ActiveRecord::StatementInvalid, /target_agencies_check/)
    end

    it "rejects future original filed dates, unknown reference keys, and document IDs in references" do
      batch = build_batch(ssa_external_original_reference: w2c_external_reference("original_filed_on" => "2026-12-11"))
      expect(batch).not_to be_valid
      expect(batch.errors.full_messages.join).to include("cannot be in the future")

      batch = build_batch(drt_external_original_reference: w2c_external_reference("original_filed_on" => "2026-12-10"))
      expect(batch).to be_valid
      expect(build_batch(drt_external_original_reference: { "document_id" => 1 })).not_to be_valid
    end

    it "refuses SSN-shaped keys and values anywhere in either external original reference without echoing them" do
      %i[ssa_external_original_reference drt_external_original_reference].each do |attribute|
        [
          w2c_external_reference("confirmation_number" => "123-45-6789"),
          w2c_external_reference("confirmation_number" => "SSN was 123456789"),
          w2c_external_reference("provider_label" => "Provider 123 45 6789"),
          w2c_external_reference("notes" => { "nested" => { "ssn" => "x" } }),
          w2c_external_reference("nested" => { "ssn" => "123456789" }),
          w2c_external_reference("123-45-6789" => "x")
        ].each do |reference|
          batch = build_batch(attribute => reference)
          expect(batch).not_to be_valid, reference.to_s
          messages = batch.errors.full_messages.join(" ")
          expect(messages).to include("cannot contain an SSN")
          expect(messages).not_to include("6789")
        end
        expect(build_batch(attribute => w2c_external_reference("confirmation_number" => "EXT-12345678"))).to be_valid
      end
    end

    it "links only same-year original W-2GU records for the agency, allowing legacy before 2026" do
      ssa = w2c_original_record(company, agency: "ssa")
      legacy = w2c_original_record(company, agency: "legacy")
      drt = w2c_original_record(company, agency: "drt")
      expect(build_batch(ssa_original_filing_record: ssa, drt_original_filing_record: legacy)).to be_valid
      expect(build_batch(ssa_original_filing_record: drt)).not_to be_valid
      expect(build_batch(ssa_original_filing_record: ssa, ssa_external_original_reference: w2c_external_reference)).not_to be_valid
      expect(build_batch(tax_year: 2024, ssa_original_filing_record: ssa)).not_to be_valid
    end

    it "blocks practice copies" do
      sandbox = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
        migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_purpose: "sandbox",
        test_workspace_expires_at: 7.days.from_now)
      expect(build_batch(company: sandbox)).not_to be_valid
    end
  end

  describe ".ready_for_filing_amendment?" do
    it "validates readiness, channel eligibility, and matching efw2c#download for SSA and DRT" do
      batch = build_batch(reason_summary: "Box 3", ssa_external_original_reference: w2c_external_reference,
        drt_external_original_reference: w2c_external_reference.except("efile_required_for_original"),
        ssa_submission_channel: "efw2c_upload")
      batch.save!
      item_for(batch).save!
      batch.assign_attributes(status: "ready_to_file", baseline_verified_at: Time.current, baseline_verified_by: admin, reviewed_at: Time.current,
        reviewed_by: admin, ssa_original_complete_verified: true,
        ssa_original_complete_metadata: { "verified_on" => "2026-12-01", "reference_or_note" => "BSO", "external_reference_fingerprint" => batch.ssa_external_reference_fingerprint })
      batch.inputs_fingerprint = batch.compute_inputs_fingerprint
      batch.save!

      args = { filing_type: "w2_gu_w3_ss", tax_year: 2025, quarter: nil, agency: "ssa", amendment_track: "" }
      # SSA efw2c_upload requires a matching efw2c#download audit log for the current inputs_fingerprint
      expect(described_class.ready_for_filing_amendment?(batch, **args)).to be(false)
      # DRT requires no EFW2C download and is ready once baseline & original are verified
      expect(described_class.ready_for_filing_amendment?(batch, **args, agency: "drt")).to be(true)

      AuditLog.record!(
        user: admin,
        company_id: company.id,
        organization_id: company.organization_id,
        action: W2cCorrectionBatch::EFW2C_DOWNLOAD_AUDIT_ACTION,
        record_type: "w2c_correction_batches",
        record_id: batch.id,
        subject_name: batch.display_name,
        metadata: { batch_id: batch.id, batch_fingerprint: batch.inputs_fingerprint, file_digest: "a" * 64 }
      )
      expect(described_class.ready_for_filing_amendment?(batch, **args)).to be(true)
      expect(described_class.ready_for_filing_amendment?(Object.new, **args)).to be(false)
    end
  end

  describe ".agency_accepted_record? and W-3c totals" do
    it "sums only boxes that changed on each item" do
      batch = build_batch.tap(&:save!)
      changed = item_for(batch).tap(&:save!)
      other = create(:employee, company: company, first_name: "Ben", last_name: "Cruz")
      name_only = W2cCorrectionItem.create!(company: company, w2c_correction_batch: batch, employee: other, before_ssn: "111223333",
        before_values: w2c_values("first_name" => "Ben", "last_name" => "Cruz", "social_security_wages" => "40000.00", "box12" => { "D" => "900.00" }),
        after_values: w2c_values("first_name" => "Ben", "last_name" => "Cruz-Lee", "social_security_wages" => "40000.00", "box12" => { "D" => "900.00" }))

      totals = W2c::W3cTotals.call([ changed, name_only ])
      expect(totals[:boxes]["social_security_wages"]).to eq(before: "50000.00", after: "51000.00", difference: "1000.00")
      expect(totals[:boxes]["medicare_wages_tips"]).to eq(before: "0.00", after: "0.00", difference: "0.00")
      expect(totals[:box12]).to eq({})
      expect(totals[:employee_count]).to eq(2)
    end
  end
end
