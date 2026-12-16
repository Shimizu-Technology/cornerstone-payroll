# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261217100000_create_check_non_clearing_proofs")

# p5.04 (#901): check_non_clearing_proofs reverses cleanly while empty, refuses
# to roll back once proof exists, and the database itself guards every proof:
# paired columns, the Guam business date, the instrument's identity, exact
# cents, clearing history, and append-only immutability.
RSpec.describe CreateCheckNonClearingProofs, :detached_check_corrections do
  let(:functions) { %w[check_non_clearing_proof_identity(text) guard_check_non_clearing_proof_insert() protect_check_non_clearing_proofs()] }
  let!(:check) { build_legacy_check! }
  let(:item) { check.item }

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  def insert!(**overrides)
    TenantScope.with_company(check.company.id) do
      CheckNonClearingProof.insert!({
        company_id: check.company.id, pay_period_id: check.period.id, payroll_item_id: item.id, source_system: "aire",
        external_workforce_snapshot_id: check.snapshot.id, confirmed_by_user_id: check.admin.id,
        operation_kind: "detached_whole_payroll_void", original_check_number: "9000", normalized_check_number: "9000",
        original_amount_cents: 51_234, proof_kind: "bank_stop_payment_confirmed",
        pending_presentment_disposition: "none_confirmed_by_bank", evidence_reference: "BANK-STOP-1",
        confirmed_on: PayrollBusinessClock.today, stop_payment_expires_on: PayrollBusinessClock.today + 30,
        reason: "Synthetic proof for the guard", idempotency_key: "guard-#{SecureRandom.hex(4)}", request_digest: "a" * 64,
        result_payload: { "final_disposition" => "synthetic" }, created_at: Time.current
      }.merge(overrides))
    end
  end

  def refused(pattern, **overrides)
    expect { ActiveRecord::Base.transaction(requires_new: true) { insert!(**overrides) } }
      .to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls the table, triggers and tenant policy with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        migrate(:down)
        expect(connection.table_exists?(:check_non_clearing_proofs)).to be(false)
        functions.each { |name| expect(connection.select_value("SELECT to_regprocedure('#{name}')::text")).to be_nil }

        migrate(:up)
        expect(connection.foreign_keys(:check_non_clearing_proofs).length).to eq(6)
        expect(connection.foreign_keys(:check_non_clearing_proofs)).to all(be_validated)
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        expect(status.fetch("check_non_clearing_proofs")).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
      end
    end
  end

  it "refuses to roll back once proof exists" do
    insert!
    expect { migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
    expect(ApplicationRecord.connection.table_exists?(:check_non_clearing_proofs)).to be(true)
  end

  it "is append-only: no update, delete or truncate" do
    insert!
    expect { ActiveRecord::Base.transaction(requires_new: true) { CheckNonClearingProof.update_all(reason: "Changed afterwards!!") } }
      .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    expect { ActiveRecord::Base.transaction(requires_new: true) { CheckNonClearingProof.delete_all } }
      .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    expect { ActiveRecord::Base.transaction(requires_new: true) { ApplicationRecord.connection.execute("TRUNCATE check_non_clearing_proofs") } }
      .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
  end

  it "normalizes check numbers in SQL exactly as CheckNumberIdentity does" do
    [ "9000", "009000", " 9000\t", "0", "000", "A-12", " a 12 ", "" ].each do |value|
      sql = ApplicationRecord.connection.select_value("SELECT check_non_clearing_proof_identity(#{ApplicationRecord.connection.quote(value)})")
      expect(sql).to eq(CheckNumberIdentity.normalize(value)), value.inspect
    end
  end

  describe "the insert guard" do
    it "accepts proof of the paycheck's exact current check" do
      expect { insert!(original_check_number: "009000") }.to change(CheckNonClearingProof, :count).by(1)
    end

    it "refuses a confirmation after today's Guam business date" do
      refused(/Guam business date/, confirmed_on: PayrollBusinessClock.today + 1, stop_payment_expires_on: PayrollBusinessClock.today + 30)
    end

    it "refuses a normalized number that is not the original's identity" do
      refused(/identity of the original/, normalized_check_number: "09000")
    end

    it "refuses another check number or inexact cents" do
      refused(/current check number/, original_check_number: "9001", normalized_check_number: "9001")
      refused(/exact net pay/, original_amount_cents: 51_233)
    end

    it "refuses a confirming user outside the organization and a paycheck of another period" do
      outsider = create(:user)
      refused(/organization/, confirmed_by_user_id: outsider.id)
      other_period = create(:pay_period, :committed, company: check.company)
      refused(/pay period|violates foreign key/, pay_period_id: other_period.id)
    end

    it "refuses a cleared check by identity, and accepts it once clearing is reversed" do
      reconcile!(item, "cleared", actor: check.admin)
      refused(/already cleared/, original_check_number: "009000")
      reconcile!(item, "clearing_reversed", actor: check.admin)
      expect { insert!(original_check_number: "009000") }.to change(CheckNonClearingProof, :count).by(1)
    end

    it "refuses a Positive Pay destruction of a delivered check" do
      refused(/delivered check/, proof_kind: "payer_destroyed_and_bank_positive_pay_voided",
        pending_presentment_disposition: "presentment_blocked_by_positive_pay_void", stop_payment_expires_on: nil,
        destruction_attestation_reference: "PAYER-SHRED-1")
    end

    it "refuses a stale-dated proof sooner than 180 days after the check date" do
      refused(/180 days/, proof_kind: "bank_stale_dated_non_honorable", pending_presentment_disposition: "presentment_rejected_stale_dated",
        stop_payment_expires_on: nil)
    end

    it "accepts a renewal of the same instrument after the number changed, and refuses one of another" do
      insert!(idempotency_key: "first")
      prior = CheckNonClearingProof.sole
      item.update_columns(check_number: "9001")
      expect { insert!(operation_kind: "stop_payment_renewal", prior_proof_id: prior.id, idempotency_key: "renewal") }
        .to change(CheckNonClearingProof, :count).by(1)
      refused(/same instrument/, operation_kind: "stop_payment_renewal", prior_proof_id: prior.id, original_amount_cents: 51_234,
        original_check_number: "9001", normalized_check_number: "9001")
    end

    it "keeps renewals strictly linear: only the current tip can be renewed" do
      insert!(idempotency_key: "root")
      root = CheckNonClearingProof.sole
      insert!(operation_kind: "stop_payment_renewal", prior_proof_id: root.id, idempotency_key: "first-renewal")
      refused(/current tip/, operation_kind: "stop_payment_renewal", prior_proof_id: root.id, idempotency_key: "second-from-root")
      tip = CheckNonClearingProof.find_by!(idempotency_key: "first-renewal")
      expect { insert!(operation_kind: "stop_payment_renewal", prior_proof_id: tip.id, idempotency_key: "from-tip") }
        .to change(CheckNonClearingProof, :count).by(1)
      index = ApplicationRecord.connection.indexes(:check_non_clearing_proofs).find { |row| row.name == "idx_cncp_one_renewal_per_proof" }
      expect(index).to have_attributes(unique: true, columns: %w[company_id prior_proof_id], where: "(prior_proof_id IS NOT NULL)")
    end

    it "refuses a renewal that is not a bank stop payment, in SQL and in the model" do
      insert!(idempotency_key: "root")
      root = CheckNonClearingProof.sole
      destroyed = { operation_kind: "stop_payment_renewal", prior_proof_id: root.id, idempotency_key: "not-a-stop",
        proof_kind: "payer_destroyed_and_bank_positive_pay_voided", pending_presentment_disposition: "presentment_blocked_by_positive_pay_void",
        destruction_attestation_reference: "PAYER-SHRED-1", stop_payment_expires_on: PayrollBusinessClock.today + 30 }
      refused(/must be a bank stop payment/, **destroyed)
      expect(CheckNonClearingProof.count).to eq(1)

      model = CheckNonClearingProof.new(root.attributes.except("id", "created_at").merge(destroyed.transform_keys(&:to_s)))
      expect(model).not_to be_valid
      expect(model.errors[:proof_kind]).to include("must be a bank stop payment for a renewal")
      model.assign_attributes(proof_kind: "bank_stop_payment_confirmed", pending_presentment_disposition: "none_confirmed_by_bank",
        destruction_attestation_reference: nil, stop_payment_expires_on: nil)
      expect(model).not_to be_valid
      expect(model.errors[:stop_payment_expires_on]).to include("is required for a renewal")

      # Read defensively: a renewal tip that is not a stop payment proves nothing.
      allow(root).to receive(:renewal_tip).and_return(CheckNonClearingProof.new(prior_proof_id: root.id, proof_kind: "payer_destroyed_and_bank_positive_pay_voided"))
      expect(root.active_on?(PayrollBusinessClock.today)).to be(false)
    end

    it "allows one retirement per instrument, and appended renewals" do
      insert!
      refused(/idx_cncp_one_retirement_per_instrument/, operation_kind: "detached_check_reissue", replacement_check_number: "9100")
    end
  end

  describe "paired check constraints" do
    let!(:check) { build_legacy_check!(delivered: false) }

    it "pairs each proof kind with its dispositions and evidence" do
      refused(/cncp_disposition_check/, proof_kind: "bank_dishonored_and_stop_placed")
      refused(/cncp_destruction_attestation_check/, destruction_attestation_reference: "SHRED")
      refused(/cncp_destruction_attestation_check/, proof_kind: "payer_destroyed_and_bank_positive_pay_voided",
        pending_presentment_disposition: "none_confirmed_by_bank", stop_payment_expires_on: nil)
      refused(/cncp_stop_payment_expiry_check/, stop_payment_expires_on: nil)
      refused(/cncp_stop_payment_expiry_check/, stop_payment_expires_on: PayrollBusinessClock.today - 1)
      refused(/cncp_evidence_reference_check/, evidence_reference: " ")
      refused(/cncp_evidence_reference_check/, evidence_reference: "x" * 256)
    end

    it "requires the operation's own columns, a real digest and a final disposition" do
      refused(/cncp_replacement_check/, operation_kind: "detached_check_reissue")
      refused(/cncp_replacement_check/, replacement_check_number: "9100")
      insert!(idempotency_key: "base")
      refused(/cncp_prior_proof_check/, prior_proof_id: CheckNonClearingProof.sole.id)
      refused(/cncp_request_digest_check/, request_digest: "A" * 64)
      refused(/cncp_result_payload_check/, result_payload: {})
      refused(/cncp_result_payload_check/, result_payload: { "ok" => true })
      refused(/cncp_amount_check|exact net pay/, original_amount_cents: 0)
      refused(/cncp_reason_check/, reason: "too short")
      refused(/cncp_source_system_check/, source_system: "other")
    end
  end
end
