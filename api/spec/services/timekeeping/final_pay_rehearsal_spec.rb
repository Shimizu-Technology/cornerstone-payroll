# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::FinalPayRehearsal do
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin") }
  let(:setup) { native_pay_setup!(company, admin) }
  let(:ana) { native_pay_employee!(company, admin, setup[:group], first_name: "Ana", pay_rate: 20) }
  let(:separated_on) { Date.new(2026, 12, 11) } # Friday
  let(:weekdays) { (7..11).map { |day| Date.new(2026, 12, day) } }
  let(:service) { described_class.new(company: company, actor: admin) }

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 9)
    setup
    authorize_native_pay!(company, admin)
  end

  let(:separation_reason) { "involuntary" }

  def separate!(employee, on: separated_on)
    TenantScope.with_company(company.id) do
      EmployeeStatusTransitionService.terminate!(employee: employee.reload, actor: admin,
        attributes: { effective_date: on.iso8601, last_worked_on: on.iso8601, reason_category: separation_reason })
    end
  end

  # A calculated final payroll holding the worker's applied Payroll time.
  def calculated_final_run!(employee)
    final = native_pay_period!(company, run_purpose: "final")
    TenantScope.with_company(company.id) do
      final.payroll_items.create!(company: company, employee: employee, employment_type: "hourly", pay_rate: 20,
        payment_delivery_method: "paper_check")
    end
    apply_native_time!(final, admin)
    calculate_native_period!(final, admin)
    final.reload
  end

  def rehearse!(employee, run, kind: "discharge", **extra)
    TenantScope.with_company(company.id) do
      service.create!(employee_id: employee.id, pay_period_id: run.id, separation_kind: kind, **extra)
    end
  end

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def delivery(rehearsal, at:, **extra)
    in_company do
      service.record_delivery!(rehearsal_id: rehearsal.id, method: "paper_check", delivered_at: at.iso8601,
        reference: "CHK-1042", **extra)
    end
  end

  describe "preview" do
    it "shows what separating would touch, with the deadline and no pay figures" do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      native_pay_shift!(company: company, employee: ana, activation: setup[:activation], work_date: Date.new(2026, 12, 14))

      preview = in_company { service.preview(employee_id: ana.id, effective_date: separated_on.iso8601, separation_kind: "discharge") }

      expect(preview["can_record_separation"]).to be(true)
      expect(preview["earned_time"]).to include("through" => "2026-12-11")
      expect(preview["pending_reviews"]["shift_count"]).to eq(0)
      expect(preview["access_revocation"]["kiosk_credential"]).to eq("none")
      expect(preview["final_pay_deadline"]).to include("rule_key" => "discharge_next_business_day", "citation" => "22 GCA § 3201(a)",
        "deadline_on" => "2026-12-14")
      expect(preview["dispute_rule"]["citation"]).to eq("22 GCA § 3202")
      expect(preview.to_s).not_to match(/gross|net_pay|pay_rate|cents/)
    end

    it "counts shifts waiting for review on or before the separation date" do
      native_pay_shift!(company: company, employee: ana, activation: setup[:activation], work_date: Date.new(2026, 12, 9))
      preview = in_company { service.preview(employee_id: ana.id, effective_date: separated_on.iso8601, separation_kind: "resignation") }
      expect(preview["pending_reviews"]).to eq("shift_count" => 1, "work_dates" => [ "2026-12-09" ])
      expect(preview["final_pay_deadline"]["rule_key"]).to eq("resignation_next_regular_payday")
    end
  end

  describe "time earned before separation, paid after the worker is separated" do
    it "reviews, applies and calculates pre-separation time after the worker is already terminated" do
      shifts = weekdays.map { |date| native_pay_shift!(company: company, employee: ana, activation: setup[:activation], work_date: date) }
      separate!(ana)
      expect(ana.reload.status).to eq("terminated")
      shifts.each do |shift|
        approve_native_shift!(company: company, shift: shift, admin: admin, group: setup[:group], activation: setup[:activation])
      end

      run = calculated_final_run!(ana)
      result = rehearse!(ana, run)

      rehearsal = result.rehearsal
      expect(result.replayed).to be(false)
      expect(rehearsal).to have_attributes(status: "calculated", separation_kind: "discharge", separated_on: separated_on,
        earned_gross_cents: 80_000, rule_key: "discharge_next_business_day", ruleset_version: Timekeeping::FinalPayRules::RULESET_VERSION)
      expect(rehearsal.deadline_on).to eq(Date.new(2026, 12, 14))
      expect(rehearsal.deadline_at).to be_within(0.001.seconds).of(Time.find_zone!("Pacific/Guam").local(2026, 12, 14).end_of_day.utc)
      expect(rehearsal.calculation["days"].map { |day| day["work_date"] }).to eq(weekdays.map(&:iso8601))
      expect(rehearsal.calculation["refused_post_separation_dates"]).to eq([])
      expect(rehearsal.events.pluck(:event_type)).to eq([ "calculated" ])
      expect(AuditLog.where(action: "final_pay_rehearsal.calculated", record_id: rehearsal.id)).to exist
      expect(Timekeeping::FinalPayRehearsal.present(rehearsal)).to include("rehearsal_only" => true, "disburses_money" => false)
    end

    it "replays the same rehearsal and refuses a different kind for the same run" do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
      run = calculated_final_run!(ana)
      first = rehearse!(ana, run).rehearsal

      again = rehearse!(ana, run)
      expect(again.replayed).to be(true)
      expect(again.rehearsal.id).to eq(first.id)
      expect { rehearse!(ana, run, kind: "resignation") }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("rehearsal_exists") }
    end

    it "refuses to apply or rehearse a work date after the separation date without a rehire" do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup,
        dates: weekdays + [ Date.new(2026, 12, 14) ])
      separate!(ana)
      final = native_pay_period!(company, run_purpose: "final")
      in_company do
        final.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20,
          payment_delivery_method: "paper_check")
      end

      expect { apply_native_time!(final, admin) }.to raise_error(Timekeeping::NativePayApply::Error) do |error|
        expect(error.code).to eq("apply_blocked")
        expect(error.details["blockers"].first).to include("code" => "post_separation_time")
        expect(error.details["blockers"].first["message"]).to include("Dec 14")
      end
      expect(final.payroll_items.first.hours_worked.to_d).to eq(0)
    end

    it "refuses a rehearsal whose paid time reaches past the separation date" do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
      run = calculated_final_run!(ana)
      # The separation date is corrected to before time already paid.
      ana.update_columns(termination_date: Date.new(2026, 12, 9))

      expect { rehearse!(ana, run) }.to raise_error(described_class::Error) do |error|
        expect(error.code).to eq("post_separation_time")
        expect(error.details["work_dates"]).to eq([ "2026-12-10", "2026-12-11" ])
      end
    end

    it "needs a separated worker, a final run, a calculated payroll and applied Payroll time" do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      final = native_pay_period!(company, run_purpose: "final")
      in_company do
        final.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20,
          payment_delivery_method: "paper_check")
      end
      codes = lambda do |kind = "discharge"|
        begin
          rehearse!(ana, final, kind: kind)
        rescue described_class::Error => e
          e.code
        end
      end

      expect(codes.call).to eq("worker_not_separated")
      separate!(ana)
      expect(codes.call).to eq("calculation_required")
      calculate_native_period!(final, admin)
      expect(codes.call).to eq("no_earned_time")

      regular = native_pay_period!(company, start_date: Date.new(2026, 12, 20), end_date: Date.new(2027, 1, 2), pay_date: Date.new(2027, 1, 7))
      expect { rehearse!(ana, regular) }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("not_a_final_run") }
      expect { rehearse!(ana, final, kind: "layoff") }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("invalid_separation_kind") }
      expect { rehearse!(ana, final, notice_given_at: Time.current.iso8601) }.to raise_error(described_class::Error) { |error| expect(error.code).to eq("notice_not_applicable") }
    end
  end

  describe "discharge and resignation deadlines" do
    before do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
    end

    let(:run) { calculated_final_run!(ana) }

    it "measures a discharge against the next Guam business day and tracks on-time against late delivery" do
      rehearsal = rehearse!(ana, run).rehearsal
      guam = Time.find_zone!("Pacific/Guam")

      on_time = delivery(rehearsal, at: guam.local(2026, 12, 14, 16))
      expect(on_time).to have_attributes(status: "delivered", on_time: true, delivery_method: "paper_check", delivery_reference: "CHK-1042")
      expect(on_time.events.pluck(:event_type)).to eq(%w[calculated delivery_recorded])
      expect { delivery(rehearsal, at: guam.local(2026, 12, 14, 17)) }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("delivery_already_recorded") }
    end

    it "marks a delivery after the deadline late and keeps the evidence" do
      rehearsal = rehearse!(ana, run).rehearsal
      late = delivery(rehearsal, at: Time.find_zone!("Pacific/Guam").local(2026, 12, 15, 9), proof_reference: "Receipt 7731")
      expect(late).to have_attributes(on_time: false, delivery_proof_reference: "Receipt 7731")
      expect(late.events.find_by(event_type: "delivery_recorded").payload).to include("on_time" => false)
    end

    context "when the separation was recorded as voluntary" do
      let(:separation_reason) { "voluntary" }

      it "measures a resignation against the next regular payday and records notice as evidence" do
        in_company { create(:pay_period, company: company, start_date: Date.new(2026, 12, 20), end_date: Date.new(2027, 1, 2), pay_date: Date.new(2027, 1, 7), status: "draft") }
        notice = Time.find_zone!("Pacific/Guam").local(2026, 12, 7, 9)

        rehearsal = rehearse!(ana, run, kind: "resignation", notice_given_at: notice.iso8601).rehearsal

        expect(rehearsal).to have_attributes(rule_key: "resignation_next_regular_payday", citation: "22 GCA § 3201(b)", deadline_on: Date.new(2027, 1, 7))
        expect(rehearsal.calculation["deadline"]["basis"]).to eq("next_regular_payday")
        expect(rehearsal.calculation["notice"]).to include("evidence_only" => true, "hours_before_separation" => 110)
        expect(delivery(rehearsal, at: Time.find_zone!("Pacific/Guam").local(2026, 12, 20, 8))).to have_attributes(on_time: true)
      end

      it "falls back to the final run's pay date when no regular payday is known" do
        rehearsal = rehearse!(ana, run, kind: "resignation").rehearsal
        expect(rehearsal.deadline_on).to eq(run.pay_date)
        expect(rehearsal.calculation["deadline"]["basis"]).to eq("final_run_pay_date")
      end

      it "refuses to rehearse a voluntary separation as a discharge" do
        expect { rehearse!(ana, run) }.to raise_error(described_class::Error) do |error|
          expect(error.code).to eq("separation_kind_mismatch")
          expect(error.details).to eq("recorded_reason" => "voluntary", "expected_kind" => "resignation")
        end
      end
    end

    it "refuses delivery evidence from the future, before separation, or with a bad method or reference" do
      rehearsal = rehearse!(ana, run).rehearsal
      guam = Time.find_zone!("Pacific/Guam")
      codes = {
        guam.local(2026, 12, 21) => "delivery_in_future",
        guam.local(2026, 12, 9) => "delivery_before_separation"
      }
      codes.each do |at, code|
        expect { delivery(rehearsal, at: at) }.to raise_error(described_class::Error) { |error| expect(error.code).to eq(code) }
      end
      expect { in_company { service.record_delivery!(rehearsal_id: rehearsal.id, method: "cash", delivered_at: guam.local(2026, 12, 14).iso8601, reference: "CHK-1") } }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("invalid_delivery_method") }
      expect { in_company { service.record_delivery!(rehearsal_id: rehearsal.id, method: "paper_check", delivered_at: guam.local(2026, 12, 14).iso8601, reference: "x") } }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("invalid_reference") }
      expect(rehearsal.reload.status).to eq("calculated")
    end
  end

  describe "disputed pay" do
    let(:guam) { Time.find_zone!("Pacific/Guam") }
    let!(:rehearsal) do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
      rehearse!(ana, calculated_final_run!(ana)).rehearsal
    end

    def dispute!(claimed: 100_000, conceded: 80_000, **extra)
      in_company do
        service.open_dispute!(rehearsal_id: rehearsal.id, total_claimed_cents: claimed, conceded_amount_cents: conceded,
          unconditional: true, **extra)
      end
    end

    def notice!(recipient, at: guam.local(2026, 12, 14, 10))
      in_company do
        service.record_notice!(rehearsal_id: rehearsal.id, recipient: recipient, recorded_at: at.iso8601, reference: "Letter #{recipient}")
      end
    end

    def pay_conceded!(at: guam.local(2026, 12, 14, 12), **extra)
      in_company do
        service.record_conceded_payment!(rehearsal_id: rehearsal.id, amount_cents: 80_000, method: "paper_check",
          delivered_at: at.iso8601, reference: "CHK-2001", unconditional: true, **extra)
      end
    end

    def resolve!(kind: "paid_in_full")
      in_company do
        service.resolve!(rehearsal_id: rehearsal.id, resolution_kind: kind, note: "Remaining wages paid after review", reference: "Case 55")
      end
    end

    def code_of
      yield
    rescue described_class::Error => e
      e.code
    end

    it "tracks both notices, the unconditional timely conceded payment and the open amount until it is explicitly resolved" do
      disputed = dispute!
      expect(disputed).to have_attributes(status: "disputed_open", total_claimed_cents: 100_000, conceded_amount_cents: 80_000,
        disputed_open_amount_cents: 20_000, conceded_unconditional: true)
      expect(disputed.missing_dispute_steps).to eq(%w[worker_notice director_of_labor_notice conceded_wages_paid])

      expect(code_of { resolve! }).to eq("dispute_compliance_incomplete")
      notice!("worker")
      expect(code_of { resolve! }).to eq("dispute_compliance_incomplete")
      notice!("director_of_labor")
      pay = pay_conceded!
      expect(pay).to have_attributes(conceded_on_time: true, disputed_open_amount_cents: 20_000, status: "disputed_open")
      expect(pay.missing_dispute_steps).to be_empty

      presented = Timekeeping::FinalPayRehearsal.present(pay)["dispute"]
      expect(presented).to include("disputed_open_amount_cents" => 20_000, "open_amount_status" => "open")
      expect(presented["compliance"]).to eq("missing" => [], "conceded_paid_on_time" => true, "complete" => true)

      resolved = resolve!
      expect(resolved).to have_attributes(status: "resolved", resolution_kind: "paid_in_full", disputed_open_amount_cents: 20_000)
      expect(Timekeeping::FinalPayRehearsal.present(resolved)["dispute"]["open_amount_status"]).to eq("resolved")
      expect(resolved.events.pluck(:event_type)).to eq(%w[calculated dispute_opened worker_notice_recorded
        director_notice_recorded conceded_payment_recorded resolved])
    end

    it "flags late conceded wages instead of calling the dispute compliant" do
      dispute!
      notice!("worker")
      notice!("director_of_labor")
      late = pay_conceded!(at: guam.local(2026, 12, 15, 9))
      expect(late.conceded_on_time).to be(false)
      expect(Timekeeping::FinalPayRehearsal.present(late)["dispute"]["compliance"]).to include("complete" => false,
        "conceded_paid_on_time" => false)
    end

    it "refuses conditional payment of the conceded wages and anything attached to them" do
      expect(code_of { in_company { service.open_dispute!(rehearsal_id: rehearsal.id, total_claimed_cents: 100_000, conceded_amount_cents: 80_000, unconditional: false) } })
        .to eq("conditional_payment_refused")
      expect(code_of { dispute!(release_required: true) }).to eq("conditional_payment_refused")
      expect(rehearsal.reload.status).to eq("calculated")

      dispute!
      expect(code_of { pay_conceded!(release_required: true) }).to eq("conditional_payment_refused")
      expect(code_of { in_company { service.record_conceded_payment!(rehearsal_id: rehearsal.id, amount_cents: 80_000, method: "paper_check", delivered_at: guam.local(2026, 12, 14).iso8601, reference: "CHK-2001", unconditional: nil) } })
        .to eq("conditional_payment_refused")
      expect(rehearsal.reload.conceded_delivered_at).to be_nil
    end

    it "refuses a payment that differs from the conceded amount, repeated notices and out-of-order steps" do
      expect(code_of { notice!("worker") }).to eq("not_disputed")
      expect(code_of { pay_conceded! }).to eq("not_disputed")
      dispute!
      expect(code_of { in_company { service.record_conceded_payment!(rehearsal_id: rehearsal.id, amount_cents: 100_000, method: "paper_check", delivered_at: guam.local(2026, 12, 14).iso8601, reference: "CHK-2001", unconditional: true) } })
        .to eq("conceded_amount_mismatch")
      notice!("worker")
      expect(code_of { notice!("worker") }).to eq("notice_already_recorded")
      expect(code_of { notice!("employer") }).to eq("invalid_recipient")
      pay_conceded!
      expect(code_of { pay_conceded! }).to eq("conceded_payment_already_recorded")
      expect(code_of { delivery(rehearsal, at: guam.local(2026, 12, 14, 9)) }).to eq("already_disputed")
    end

    it "validates the claim: whole cents, conceded within the claim, and something left open" do
      expect(code_of { dispute!(claimed: 100_000, conceded: 100_001) }).to eq("conceded_exceeds_claim")
      expect(code_of { dispute!(claimed: 100_000, conceded: 100_000) }).to eq("nothing_disputed")
      expect(code_of { dispute!(claimed: -5, conceded: 0) }).to eq("invalid_amount")
      expect(code_of { dispute!(claimed: "12.5", conceded: 0) }).to eq("invalid_amount")
      expect(rehearsal.reload.disputed?).to be(false)
      dispute!(claimed: 50_000, conceded: 0)
      expect(rehearsal.reload.disputed_open_amount_cents).to eq(50_000)
      expect(code_of { dispute! }).to eq("already_disputed")
    end

    it "refuses a dispute after delivery and a resolution without a reason" do
      delivery(rehearsal, at: guam.local(2026, 12, 14, 9))
      expect(code_of { dispute! }).to eq("already_delivered")
    end

    it "refuses a resolution without a valid kind or a note" do
      dispute!
      notice!("worker")
      notice!("director_of_labor")
      pay_conceded!
      expect(code_of { resolve!(kind: "zeroed_out") }).to eq("invalid_resolution")
      expect(code_of { in_company { service.resolve!(rehearsal_id: rehearsal.id, resolution_kind: "paid_in_full", note: "ok", reference: "Case 55") } }).to eq("invalid_note")
      resolve!
      expect(code_of { resolve! }).to eq("already_resolved")
    end
  end

  describe "dark gate" do
    it "answers module_switched_off for a company outside the demo gate and for a switched-off phone clock" do
      real = create(:company, organization: organization, name: "Real Client", payroll_environment: "live")
      expect { described_class.new(company: real, actor: admin).create!(employee_id: 1, pay_period_id: 1, separation_kind: "discharge") }
        .to raise_error(described_class::Error) { |error| expect([ error.code, error.status ]).to eq([ "module_switched_off", :not_found ]) }

      ana
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: admin, expected_id: setup[:activation].id, reason: "Switch off the rehearsal")
      end
      expect(described_class.enabled_for?(company)).to be(false)
      expect { in_company { service.preview(employee_id: ana.id, effective_date: "2026-12-11", separation_kind: "discharge") } }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("module_switched_off") }
    end

    it "refuses a View As session" do
      grant = instance_double(ViewAsGrant)
      allow(Current).to receive(:view_as_grant).and_return(grant)
      expect { in_company { service.create!(employee_id: 1, pay_period_id: 1, separation_kind: "discharge") } }.to raise_error(ActiveRecord::ReadOnlyError)
    end

    it "does not see another company's worker or run" do
      other_org = create(:organization)
      other = native_pay_company!(organization: other_org, name: "Other Demo Kitchen")
      other_admin = create(:user, role: :org_admin, organization: other_org, company: other)
      other_setup = native_pay_setup!(other, other_admin)
      stranger = native_pay_employee!(other, other_admin, other_setup[:group], first_name: "Sam")
      setup
      expect { in_company { service.preview(employee_id: stranger.id, effective_date: "2026-12-11", separation_kind: "discharge") } }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("employee_not_found") }
    end
  end
end
