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
      service.record_delivery!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, method: "paper_check", delivered_at: at.iso8601,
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
      expect { in_company { service.record_delivery!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, method: "cash", delivered_at: guam.local(2026, 12, 14).iso8601, reference: "CHK-1") } }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("invalid_delivery_method") }
      expect { in_company { service.record_delivery!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, method: "paper_check", delivered_at: guam.local(2026, 12, 14).iso8601, reference: "x") } }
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
        service.open_dispute!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, total_claimed_cents: claimed, conceded_amount_cents: conceded,
          unconditional: true, **extra)
      end
    end

    def notice!(recipient, at: guam.local(2026, 12, 14, 10))
      in_company do
        service.record_notice!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, recipient: recipient, recorded_at: at.iso8601, reference: "Letter #{recipient}")
      end
    end

    def pay_conceded!(at: guam.local(2026, 12, 14, 12), **extra)
      in_company do
        service.record_conceded_payment!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, amount_cents: 80_000, method: "paper_check",
          delivered_at: at.iso8601, reference: "CHK-2001", unconditional: true, **extra)
      end
    end

    def resolve!(kind: "paid_in_full")
      in_company do
        service.resolve!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, resolution_kind: kind, note: "Remaining wages paid after review", reference: "Case 55")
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
      expect(code_of { in_company { service.open_dispute!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, total_claimed_cents: 100_000, conceded_amount_cents: 80_000, unconditional: false) } })
        .to eq("conditional_payment_refused")
      expect(code_of { dispute!(release_required: true) }).to eq("conditional_payment_refused")
      expect(rehearsal.reload.status).to eq("calculated")

      dispute!
      expect(code_of { pay_conceded!(release_required: true) }).to eq("conditional_payment_refused")
      expect(code_of { in_company { service.record_conceded_payment!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, amount_cents: 80_000, method: "paper_check", delivered_at: guam.local(2026, 12, 14).iso8601, reference: "CHK-2001", unconditional: nil) } })
        .to eq("conditional_payment_refused")
      expect(rehearsal.reload.conceded_delivered_at).to be_nil
    end

    it "accepts only a real boolean, or exactly \"true\" or \"false\", for unconditional and release_required" do
      open_with = lambda do |unconditional, release_required = false|
        code_of do
          in_company do
            service.open_dispute!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, total_claimed_cents: 100_000,
              conceded_amount_cents: 80_000, unconditional: unconditional, release_required: release_required)
          end
        end
      end
      [ "no", "unknown", "1", "yes", "TRUE", "", 1, 0, [ true ], { "value" => true } ].each do |value|
        expect(open_with.call(value)).to eq("invalid_boolean"), "unconditional: #{value.inspect}"
        expect(open_with.call(true, value)).to eq("invalid_boolean"), "release_required: #{value.inspect}"
      end
      expect(open_with.call(nil)).to eq("conditional_payment_refused")
      expect(open_with.call(true, nil)).to eq("invalid_boolean")
      expect(open_with.call("false")).to eq("conditional_payment_refused")
      expect(open_with.call(true, "true")).to eq("conditional_payment_refused")
      expect(rehearsal.reload.status).to eq("calculated")

      expect(open_with.call("true", "false")).to be_a(TimekeepingFinalPayRehearsal)
      pay_with = lambda do |unconditional, release_required = false|
        code_of do
          in_company do
            service.record_conceded_payment!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, amount_cents: 80_000,
              method: "paper_check", delivered_at: guam.local(2026, 12, 14, 12).iso8601, reference: "CHK-2001", unconditional: unconditional,
              release_required: release_required)
          end
        end
      end
      %w[no unknown 1].each do |value|
        expect(pay_with.call(value)).to eq("invalid_boolean")
        expect(pay_with.call(true, value)).to eq("invalid_boolean")
      end
      expect(pay_with.call(true, nil)).to eq("invalid_boolean")
      expect(pay_with.call(true, "true")).to eq("conditional_payment_refused")
      expect(pay_with.call(nil)).to eq("conditional_payment_refused")
      expect(rehearsal.reload.conceded_delivered_at).to be_nil
      expect(pay_with.call("true")).to be_a(TimekeepingFinalPayRehearsal)
    end

    it "copies no pay figures into the company audit log" do
      dispute!
      notice!("worker")
      notice!("director_of_labor")
      pay_conceded!
      resolve!
      logs = AuditLog.where(record_type: "TimekeepingFinalPayRehearsal", record_id: rehearsal.id)
      expect(logs.pluck(:action)).to include("final_pay_rehearsal.calculated", "final_pay_rehearsal.dispute_opened",
        "final_pay_rehearsal.conceded_payment_recorded", "final_pay_rehearsal.resolved")
      logs.each do |log|
        expect(log.metadata.keys.grep(/cents|gross|amount|wage|claimed|conceded/)).to be_empty, log.metadata.inspect
        expect(log.metadata).to include("rehearsal_id" => rehearsal.id, "rehearsal_only" => true, "disburses_money" => false)
        expect(log.metadata.values.map(&:to_s)).not_to include("100000", "80000", "20000", rehearsal.earned_gross_cents.to_s)
      end
      # The detailed evidence stays on the rehearsal's own events.
      expect(rehearsal.events.find_by(event_type: "dispute_opened").payload).to include("total_claimed_cents" => 100_000)
    end

    it "refuses a payment that differs from the conceded amount, repeated notices and out-of-order steps" do
      expect(code_of { notice!("worker") }).to eq("not_disputed")
      expect(code_of { pay_conceded! }).to eq("not_disputed")
      dispute!
      expect(code_of { in_company { service.record_conceded_payment!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, amount_cents: 100_000, method: "paper_check", delivered_at: guam.local(2026, 12, 14).iso8601, reference: "CHK-2001", unconditional: true) } })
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
      expect(code_of { in_company { service.resolve!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, resolution_kind: "paid_in_full", note: "ok", reference: "Case 55") } }).to eq("invalid_note")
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

  describe "access revalidation under the Company lock" do
    let(:other_org) { create(:organization) }
    let(:other_company) { native_pay_company!(organization: other_org, name: "Other Demo Kitchen") }

    before { ana }

    def create_as(actor, **extra)
      in_company do
        described_class.new(company: company, actor: actor, **extra)
          .create!(employee_id: ana.id, pay_period_id: 0, separation_kind: "discharge")
      end
    end

    def error_of
      yield
    rescue described_class::Error => e
      [ e.code, e.status ]
    end

    it "refuses a direct service call from a time supervisor, a client and a user from another company" do
      # Demo supervisors and clients need an approved demo email; the role policy is what is under test.
      supervisor = build(:user, role: :time_supervisor, organization: organization, company: company).tap { |user| user.save!(validate: false) }
      client = build(:user, role: :client, organization: organization, company: company).tap { |user| user.save!(validate: false) }
      stranger = create(:user, role: :org_admin, organization: other_org, company: other_company)

      [ supervisor, client, stranger ].each do |actor|
        expect(error_of { create_as(actor) }).to eq([ "forbidden", :forbidden ]), "#{actor.role} should be refused"
      end
      expect(TimekeepingFinalPayRehearsal.unscoped.where(company_id: company.id)).to be_empty
      # An administrator of this company passes the gate and reaches the pay period lookup.
      expect(error_of { create_as(admin) }).to eq([ "pay_period_not_found", :not_found ])
    end

    it "reloads the actor under the lock, so an administrator revoked after authorization is refused" do
      authorized = admin
      expect(error_of { create_as(authorized) }).to eq([ "pay_period_not_found", :not_found ])
      User.where(id: admin.id).update_all(active: false)
      expect(authorized.active).to be(true) # the caller's copy is stale
      expect(error_of { create_as(authorized) }).to eq([ "forbidden", :forbidden ])
    end

    it "runs the caller's revalidation inside the lock and commits nothing when it refuses" do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
      run = calculated_final_run!(ana)
      seen = []
      revoked = Class.new(StandardError)
      refusing = lambda do |locked|
        seen << [ locked.id, ActiveRecord::Base.connection.transaction_open? ]
        raise revoked
      end

      expect { rehearse_with(run, revalidate: refusing) }.to raise_error(revoked)
      expect(seen).to eq([ [ company.id, true ] ])
      expect(TimekeepingFinalPayRehearsal.unscoped.where(company_id: company.id)).to be_empty
      expect(TimekeepingFinalPayRehearsalEvent.unscoped.where(company_id: company.id)).to be_empty

      allowing = ->(locked) { seen << [ locked.id, :allowed ] }
      expect(rehearse_with(run, revalidate: allowing).rehearsal).to be_persisted
      expect(seen.last).to eq([ company.id, :allowed ])
    end

    def rehearse_with(run, revalidate:)
      in_company do
        described_class.new(company: company, actor: admin, revalidate: revalidate)
          .create!(employee_id: ana.id, pay_period_id: run.id, separation_kind: "discharge")
      end
    end
  end

  describe "member writes are scoped to the worker named in the path" do
    let!(:rehearsal) do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
      rehearse!(ana, calculated_final_run!(ana)).rehearsal
    end
    let(:ben) { native_pay_employee!(company, admin, setup[:group], first_name: "Ben") }
    let(:guam) { Time.find_zone!("Pacific/Guam") }

    it "answers rehearsal_not_found for another worker's id or a missing worker and leaves the rehearsal untouched" do
      [ ben.id, 0 ].each do |wrong_employee_id|
        calls = {
          delivery: -> { service.record_delivery!(rehearsal_id: rehearsal.id, employee_id: wrong_employee_id, method: "paper_check",
            delivered_at: guam.local(2026, 12, 14, 9).iso8601, reference: "CHK-9") },
          dispute: -> { service.open_dispute!(rehearsal_id: rehearsal.id, employee_id: wrong_employee_id, total_claimed_cents: 100_000,
            conceded_amount_cents: 80_000, unconditional: true) },
          notice: -> { service.record_notice!(rehearsal_id: rehearsal.id, employee_id: wrong_employee_id, recipient: "worker",
            recorded_at: guam.local(2026, 12, 14, 9).iso8601, reference: "Letter 1") },
          conceded: -> { service.record_conceded_payment!(rehearsal_id: rehearsal.id, employee_id: wrong_employee_id, amount_cents: 1,
            method: "paper_check", delivered_at: guam.local(2026, 12, 14, 9).iso8601, reference: "CHK-9", unconditional: true) },
          resolution: -> { service.resolve!(rehearsal_id: rehearsal.id, employee_id: wrong_employee_id, resolution_kind: "paid_in_full",
            note: "Remaining wages paid after review", reference: "Case 55") }
        }
        calls.each do |name, call|
          error = begin
            in_company(&call)
            nil
          rescue described_class::Error => e
            e
          end
          expect(error&.code).to eq("rehearsal_not_found"), "#{name} with worker #{wrong_employee_id}"
          expect(error.status).to eq(:not_found)
        end
      end
      expect(rehearsal.reload).to have_attributes(status: "calculated", delivered_at: nil, disputed_at: nil)
      expect(rehearsal.events.pluck(:event_type)).to eq([ "calculated" ])
    end
  end

  describe "separation preview accuracy" do
    let(:guam) { Time.find_zone!("Pacific/Guam") }

    def preview
      in_company { service.preview(employee_id: ana.id, effective_date: separated_on.iso8601, separation_kind: "discharge") }
    end

    def decide!(shift, status, number:)
      in_company do
        TimekeepingShiftReviewDecision.create!(company: company, clock_subject: shift.clock_subject, employee_id: ana.id, shift: shift,
          module_switch: setup[:activation], review_group: setup[:group], actor_user: admin, decision_number: number,
          supersedes_decision: shift.review_decisions.order(:decision_number).last, target_source_revision: 0, review_status: status,
          overtime_authorization_status: "not_applicable", compensable_worked_seconds: shift.worked_seconds,
          reason: "Reviewed for the rehearsal", action_key: "decide-#{shift.id}-#{number}",
          request_fingerprint: Digest::SHA256.hexdigest("decide-#{shift.id}-#{number}"), decided_at: Time.current)
      end
    end

    def correct!(shift, revision: 1, work_date: shift.clock_in_work_date)
      in_at = guam.local(work_date.year, work_date.month, work_date.day, 9).utc
      in_company do
        TimekeepingShiftCorrection.create!(company: company, clock_subject: shift.clock_subject, employee_id: ana.id, shift: shift,
          module_switch: setup[:activation], review_group_id: setup[:group].id, actor_user: admin, revision_number: revision,
          corrected_clocked_in_at: in_at, corrected_clocked_out_at: in_at + 8.hours, corrected_clock_in_work_date: work_date,
          corrected_clock_out_work_date: work_date, corrected_workweek_started_on: work_date - work_date.wday.days, timezone: "Pacific/Guam",
          corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, corrected_worked_seconds: 28_800,
          reason: "Fixed the clock times", action_key: "correct-#{shift.id}-#{revision}",
          request_fingerprint: Digest::SHA256.hexdigest("correct-#{shift.id}-#{revision}"), recorded_at: Time.current)
      end
    end

    it "keeps shifts whose latest review does not stand pending and leaves a current denial settled" do
      unreviewed = native_pay_shift!(company: company, employee: ana, activation: setup[:activation], work_date: Date.new(2026, 12, 8))
      sent_back, edited, denied, approved = approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup,
        dates: [ Date.new(2026, 12, 9), Date.new(2026, 12, 10), Date.new(2026, 12, 11), Date.new(2026, 12, 7) ])
      decide!(sent_back, "needs_correction", number: 2)
      correct!(edited)
      decide!(denied, "denied", number: 2)

      expect(preview["pending_reviews"]).to eq("shift_count" => 3, "work_dates" => %w[2026-12-08 2026-12-09 2026-12-10])
      expect([ unreviewed, approved ]).to all(be_present)

      # A denial that a later correction supersedes is pending again.
      correct!(denied)
      expect(preview["pending_reviews"]["work_dates"]).to eq(%w[2026-12-08 2026-12-09 2026-12-10 2026-12-11])
    end

    it "judges a shift on its corrected work date" do
      shift, = approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: [ Date.new(2026, 12, 9) ])
      correct!(shift, work_date: Date.new(2026, 12, 14))

      result = preview
      expect(result["pending_reviews"]["shift_count"]).to eq(0)
      expect(result["earned_time"]).to include("after_separation_day_count" => 1, "after_separation_dates" => [ "2026-12-14" ])
    end

    it "counts days carried only by reversed, voided, parallel or retired payrolls as unpaid" do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
      run = calculated_final_run!(ana)
      item = run.payroll_items.first
      batch = create(:historical_import_batch, company: company)
      expect(preview["earned_time"]).to include("day_count" => 5, "unpaid_day_count" => 0)

      {
        "a reversed paycheck" => [ item, { payroll_reversed_at: Time.current, payroll_reversed_by_id: admin.id, payroll_reversal_reason: "Wrong account" }, { payroll_reversed_at: nil, payroll_reversed_by_id: nil, payroll_reversal_reason: nil } ],
        "a voided run" => [ run, { correction_status: "voided" }, { correction_status: nil } ],
        "retired history" => [ run, { status: "retired_history", retired_to_historical_import_batch_id: batch.id },
          { status: "calculated", retired_to_historical_import_batch_id: nil } ]
      }.each do |label, (record, change, undo)|
        record.update_columns(change)
        expect(preview["earned_time"]["unpaid_day_count"]).to eq(5), label
        record.update_columns(undo)
        expect(preview["earned_time"]["unpaid_day_count"]).to eq(0), "#{label} undone"
      end
      # A parallel run can never be cleared once it exists, so it goes last.
      run.update_columns(parallel_run: true)
      expect(preview["earned_time"]["unpaid_day_count"]).to eq(5)
    end

    describe "a voided final payroll replaced by void and redo" do
      let(:run) do
        approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
        separate!(ana)
        calculated_final_run!(ana)
      end

      # PayPeriodCorrectionService copies the paychecks to the correction run but
      # never the time allocations, so the days stay on the voided source run.
      def void_and_redo!(source, **period)
        source.update_columns(correction_status: "voided")
        in_company do
          correction = create(:pay_period, company: company, start_date: source.start_date, end_date: source.end_date,
            pay_date: source.pay_date, status: "draft", run_purpose: "correction", **period)
          correction.update_columns(correction_status: "correction", source_pay_period_id: source.id)
          source.update_columns(superseded_by_id: correction.id)
          item = correction.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20,
            payment_delivery_method: "paper_check")
          [ correction, item ]
        end
      end

      it "keeps the days paid while a live correction run holds a paycheck for the worker" do
        void_and_redo!(run)

        expect(preview["earned_time"]).to include("day_count" => 5, "unpaid_day_count" => 0)
      end

      it "follows the correction chain through an earlier voided correction" do
        first, = void_and_redo!(run)
        first.update_columns(correction_status: "voided")
        in_company do
          second = create(:pay_period, company: company, start_date: run.start_date, end_date: run.end_date, pay_date: run.pay_date,
            status: "draft", run_purpose: "correction")
          second.update_columns(correction_status: "correction", source_pay_period_id: first.id)
          first.update_columns(superseded_by_id: second.id)
          second.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20,
            payment_delivery_method: "paper_check")
        end

        expect(preview["earned_time"]).to include("unpaid_day_count" => 0)
      end

      it "counts the days unpaid when no correction run replaces the voided payroll" do
        run.update_columns(correction_status: "voided")

        expect(preview["earned_time"]).to include("day_count" => 5, "unpaid_day_count" => 5)
      end

      it "counts the days unpaid when the correction run's paycheck is reversed" do
        _correction, item = void_and_redo!(run)
        item.update_columns(payroll_reversed_at: Time.current, payroll_reversed_by_id: admin.id, payroll_reversal_reason: "Wrong account")

        expect(preview["earned_time"]).to include("unpaid_day_count" => 5)
      end

      it "counts the days unpaid when the correction run is parallel or retired history" do
        correction, = void_and_redo!(run)
        batch = create(:historical_import_batch, company: company)
        correction.update_columns(status: "retired_history", retired_to_historical_import_batch_id: batch.id)
        expect(preview["earned_time"]).to include("unpaid_day_count" => 5)

        correction.update_columns(status: "draft", retired_to_historical_import_batch_id: nil)
        expect(preview["earned_time"]).to include("unpaid_day_count" => 0)
        correction.update_columns(parallel_run: true)
        expect(preview["earned_time"]).to include("unpaid_day_count" => 5)
      end

      it "counts the days unpaid when the correction run holds a paycheck only for another worker" do
        correction, item = void_and_redo!(run)
        item.update_columns(employee_id: create(:employee, company: company).id)

        expect(correction.payroll_items.pluck(:employee_id)).not_to include(ana.id)
        expect(preview["earned_time"]).to include("unpaid_day_count" => 5)
      end
    end

    it "surfaces an unapproved shift after the separation date and an overnight shift that runs past it" do
      native_pay_shift!(company: company, employee: ana, activation: setup[:activation], work_date: Date.new(2026, 12, 14))
      in_company do
        subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: ana.id)
        in_at = guam.local(2026, 12, 11, 22).utc
        TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: setup[:activation], status: "completed",
          entry_source: "phone", timezone: "Pacific/Guam", clocked_in_at: in_at, clocked_out_at: in_at + 4.hours,
          clock_in_work_date: separated_on, clock_out_work_date: separated_on + 1, workweek_started_on: Date.new(2026, 12, 6),
          paid_break_seconds: 0, unpaid_break_seconds: 0, worked_seconds: 14_400)
      end

      earned = preview["earned_time"]
      expect(earned).to include("after_separation_day_count" => 2, "after_separation_dates" => %w[2026-12-12 2026-12-14])
    end

    it "counts open breaks only on shifts that started on or before the separation date" do
      ana
      in_company do
        subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: ana.id)
        in_at = guam.local(2026, 12, 14, 8).utc
        shift = TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: setup[:activation], status: "on_break",
          entry_source: "phone", timezone: "Pacific/Guam", clocked_in_at: in_at, clock_in_work_date: Date.new(2026, 12, 14),
          workweek_started_on: Date.new(2026, 12, 13), paid_break_seconds: 0, unpaid_break_seconds: 0)
        TimekeepingBreak.create!(company: company, clock_subject: subject, employee: ana, shift: shift, module_switch: setup[:activation],
          break_type: "paid_rest", capture_channel: "manual_recovery", actor_user: admin, status: "active", started_at: in_at + 2.hours,
          start_work_date: Date.new(2026, 12, 14), workweek_started_on: Date.new(2026, 12, 13), timezone: "Pacific/Guam",
          paid: true, start_action_key: "after-sep-break")
      end

      expect(preview["open_work"]).to eq("open_shift_count" => 0, "open_break_count" => 0)
    end
  end

  describe "timestamp boundaries" do
    let(:guam) { Time.find_zone!("Pacific/Guam") }
    let!(:rehearsal) do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
      rehearse!(ana, calculated_final_run!(ana)).rehearsal
    end

    it "truncates to microseconds so a nanosecond timestamp at the deadline records on time without a check violation" do
      expect(rehearsal.deadline_at.nsec % 1000).to eq(0)
      nanosecond = guam.local(2026, 12, 14).end_of_day.utc.iso8601(9)
      expect(nanosecond).to end_with("59.999999999Z")

      delivered = deliver_iso(rehearsal, nanosecond)
      expect(delivered).to have_attributes(on_time: true)
      expect(delivered.delivered_at).to eq(rehearsal.deadline_at)
    end

    it "marks the first microsecond past the deadline late" do
      expect(deliver_iso(rehearsal, "2026-12-15T00:00:00.000000+10:00")).to have_attributes(on_time: false)
    end

    it "rejects the last microsecond of the day before the separation date and accepts its first moment" do
      expect { deliver_iso(rehearsal, "2026-12-10T23:59:59.999999+10:00") }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("delivery_before_separation") }
      expect { deliver_iso(rehearsal, "2026-12-10T23:59:59.9999999+10:00") }
        .to raise_error(described_class::Error) { |error| expect(error.code).to eq("delivery_before_separation") }
      expect(rehearsal.reload.status).to eq("calculated")
      expect(deliver_iso(rehearsal, "2026-12-11T00:00:00+10:00").delivered_at).to be_present
    end

    def deliver_iso(rehearsal, iso)
      in_company do
        service.record_delivery!(rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, method: "paper_check",
          delivered_at: iso, reference: "CHK-1042")
      end
    end
  end

  describe "gate before input validation" do
    it "answers module_switched_off, whatever was sent, for a company outside the demo gate or with the switch off" do
      real = create(:company, organization: organization, name: "Real Client", payroll_environment: "live")
      ana
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: admin, expected_id: setup[:activation].id, reason: "Switch off the rehearsal")
      end

      [ real, company ].each do |target|
        gated = described_class.new(company: target, actor: admin)
        calls = [
          -> { gated.preview(employee_id: 0, effective_date: "garbage", separation_kind: "layoff") },
          -> { gated.create!(employee_id: 0, pay_period_id: 0, separation_kind: "layoff", notice_given_at: "garbage") },
          -> { gated.record_notice!(rehearsal_id: 0, employee_id: 0, recipient: "nobody", recorded_at: "garbage", reference: "") },
          -> { gated.record_delivery!(rehearsal_id: 0, employee_id: 0, method: "cash", delivered_at: "garbage", reference: "") },
          -> { gated.open_dispute!(rehearsal_id: 0, employee_id: 0, total_claimed_cents: "x", conceded_amount_cents: "y", unconditional: nil) },
          -> { gated.record_conceded_payment!(rehearsal_id: 0, employee_id: 0, amount_cents: "x", method: "cash", delivered_at: "x", reference: "", unconditional: nil) },
          -> { gated.resolve!(rehearsal_id: 0, employee_id: 0, resolution_kind: "x", note: "", reference: "") }
        ]
        calls.each do |call|
          error = begin
            in_company(&call)
            nil
          rescue described_class::Error => e
            e
          end
          expect([ error&.code, error&.status ]).to eq([ "module_switched_off", :not_found ])
        end
      end
    end

    it "treats a legacy demo company, which the database guard refuses, as switched off" do
      legacy = create(:company, organization: organization, name: "Legacy Demo", payroll_environment: "live", demo: false,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo" })
      allow(legacy).to receive(:legacy_demo?).and_return(true)
      expect(legacy.demo?).to be(true)
      expect(described_class.demo_gate?(legacy)).to be(false)
      expect(described_class.demo_gate?(company)).to be(true)
    end
  end

  describe "create! guards" do
    before do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
    end

    let(:run) { calculated_final_run!(ana) }

    def code_of
      yield
    rescue described_class::Error => e
      e.code
    end

    it "refuses a reversed paycheck with a plain error" do
      run.payroll_items.first.update_columns(payroll_reversed_at: Time.current, payroll_reversed_by_id: admin.id, payroll_reversal_reason: "Wrong account")
      expect(code_of { rehearse!(ana, run) }).to eq("paycheck_reversed")
      expect(TimekeepingFinalPayRehearsal.unscoped.where(company_id: company.id)).to be_empty
    end

    it "refuses a final run paid before the separation date instead of hitting the database deadline check" do
      run.update_columns(pay_date: Date.new(2026, 12, 10))
      # A discharge deadline is always after separation; a resignation with no regular payday rides on the run's pay date.
      EmployeeStatusEvent.unscoped.where(employee_id: ana.id, event_type: "terminated").update_all(reason_category: "voluntary")
      expect(code_of { rehearse!(ana, run, kind: "resignation") }).to eq("deadline_before_separation")
      expect(TimekeepingFinalPayRehearsal.unscoped.where(company_id: company.id)).to be_empty
    end

    it "refuses a resignation notice after the separation date or in the future, and a notice that differs on replay" do
      EmployeeStatusEvent.unscoped.where(employee_id: ana.id, event_type: "terminated").update_all(reason_category: "voluntary")
      guam = Time.find_zone!("Pacific/Guam")
      expect(code_of { rehearse!(ana, run, kind: "resignation", notice_given_at: guam.local(2026, 12, 12, 9).iso8601) }).to eq("notice_after_separation")
      expect(code_of { rehearse!(ana, run, kind: "resignation", notice_given_at: guam.local(2026, 12, 21).iso8601) }).to eq("notice_in_future")

      notice = guam.local(2026, 12, 7, 9).iso8601
      first = rehearse!(ana, run, kind: "resignation", notice_given_at: notice)
      expect(first.replayed).to be(false)
      expect(rehearse!(ana, run, kind: "resignation", notice_given_at: notice).replayed).to be(true)
      expect(code_of { rehearse!(ana, run, kind: "resignation", notice_given_at: guam.local(2026, 12, 8, 9).iso8601) }).to eq("rehearsal_notice_conflict")
      expect(code_of { rehearse!(ana, run, kind: "resignation") }).to eq("rehearsal_notice_conflict")
    end
  end

  describe "regular payday selection" do
    def regular(start_on, end_on, pay_on, **extra)
      in_company { create(:pay_period, company: company, start_date: start_on, end_date: end_on, pay_date: pay_on, status: "draft", **extra) }
    end

    it "does not pick a payday that belongs to a period that ended before the separation date" do
      regular(Date.new(2026, 11, 29), Date.new(2026, 12, 5), Date.new(2026, 12, 11)) # Friday payday for the prior period
      next_period = regular(Date.new(2026, 12, 6), Date.new(2026, 12, 19), Date.new(2026, 12, 24))

      in_company do
        expect(Timekeeping::FinalPayRules.regular_payday(company.id, separated_on)).to eq(next_period.pay_date)
        # A period that covers the separation date still counts, with its payday on or after it.
        expect(Timekeeping::FinalPayRules.regular_payday(company.id, Date.new(2026, 12, 19))).to eq(next_period.pay_date)
      end
    end

    it "falls back to the first payday after the separation date when no period covers it" do
      regular(Date.new(2026, 11, 29), Date.new(2026, 12, 5), Date.new(2026, 12, 11))
      later = regular(Date.new(2026, 11, 22), Date.new(2026, 11, 28), Date.new(2026, 12, 14))

      in_company { expect(Timekeeping::FinalPayRules.regular_payday(company.id, separated_on)).to eq(later.pay_date) }
      in_company { expect(Timekeeping::FinalPayRules.regular_payday(company.id, Date.new(2026, 12, 14))).to be_nil }
    end

    it "uses only the worker's pay schedule when it is known" do
      weekly = create(:company_pay_schedule, company: company, frequency: "weekly", period_rule: "weekly", period_start_weekday: 0,
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 5, effective_on: Date.new(2024, 1, 1), ends_on: Date.new(2026, 12, 31))
      monthly = create(:company_pay_schedule, company: company, frequency: "monthly", period_rule: "manual", pay_date_rule: "manual",
        pay_date_offset_days: nil, effective_on: Date.new(2027, 1, 1))
      week = regular(Date.new(2026, 12, 6), Date.new(2026, 12, 12), Date.new(2026, 12, 17))
      month = regular(Date.new(2026, 12, 1), Date.new(2026, 12, 31), Date.new(2027, 1, 5))
      week.update_columns(company_pay_schedule_id: weekly.id)
      month.update_columns(company_pay_schedule_id: monthly.id)

      in_company do
        expect(Timekeeping::FinalPayRules.regular_payday(company.id, separated_on)).to eq(week.pay_date)
        expect(Timekeeping::FinalPayRules.regular_payday(company.id, separated_on, company_pay_schedule_id: weekly.id)).to eq(week.pay_date)
        expect(Timekeeping::FinalPayRules.regular_payday(company.id, separated_on, company_pay_schedule_id: monthly.id)).to eq(month.pay_date)
      end
    end

    it "uses the schedule on the worker's paychecks when it previews a resignation deadline" do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
      weekly = create(:company_pay_schedule, company: company, frequency: "weekly", period_rule: "weekly", period_start_weekday: 0,
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 5, effective_on: Date.new(2024, 1, 1), ends_on: Date.new(2026, 12, 31))
      monthly = create(:company_pay_schedule, company: company, frequency: "monthly", period_rule: "manual", pay_date_rule: "manual",
        pay_date_offset_days: nil, effective_on: Date.new(2027, 1, 1))
      week = regular(Date.new(2026, 12, 6), Date.new(2026, 12, 12), Date.new(2026, 12, 17))
      month = regular(Date.new(2026, 12, 1), Date.new(2026, 12, 31), Date.new(2027, 1, 5))
      week.update_columns(company_pay_schedule_id: weekly.id)
      month.update_columns(company_pay_schedule_id: monthly.id)
      in_company { month.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20, payment_delivery_method: "paper_check") }

      preview = in_company { service.preview(employee_id: ana.id, effective_date: separated_on.iso8601, separation_kind: "resignation") }
      expect(preview["final_pay_deadline"]["deadline_on"]).to eq("2027-01-05") # not the weekly schedule's Dec 17
    end

    it "ignores a reversed or voided paycheck when it picks the worker's pay schedule" do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
      weekly = create(:company_pay_schedule, company: company, frequency: "weekly", period_rule: "weekly", period_start_weekday: 0,
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 5, effective_on: Date.new(2024, 1, 1), ends_on: Date.new(2026, 12, 31))
      monthly = create(:company_pay_schedule, company: company, frequency: "monthly", period_rule: "manual", pay_date_rule: "manual",
        pay_date_offset_days: nil, effective_on: Date.new(2027, 1, 1))
      week = regular(Date.new(2026, 12, 6), Date.new(2026, 12, 12), Date.new(2026, 12, 17))
      month = regular(Date.new(2026, 12, 1), Date.new(2026, 12, 31), Date.new(2027, 1, 5))
      week.update_columns(company_pay_schedule_id: weekly.id)
      month.update_columns(company_pay_schedule_id: monthly.id)
      in_company do
        week.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20, payment_delivery_method: "paper_check")
        # The later monthly paycheck is reversed, so it does not name the schedule.
        month.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20,
          payment_delivery_method: "paper_check", payroll_reversed_at: Time.current, payroll_reversed_by_id: admin.id,
          payroll_reversal_reason: "Wrong account")
      end

      preview = in_company { service.preview(employee_id: ana.id, effective_date: separated_on.iso8601, separation_kind: "resignation") }
      expect(preview["final_pay_deadline"]["deadline_on"]).to eq("2026-12-17")
    end

    it "falls back to the company's regular periods when the worker's schedule has none left" do
      weekly = create(:company_pay_schedule, company: company, frequency: "weekly", period_rule: "weekly", period_start_weekday: 0,
        pay_date_rule: "days_after_period_end", pay_date_offset_days: 5, effective_on: Date.new(2024, 1, 1), ends_on: Date.new(2026, 12, 5))
      monthly = create(:company_pay_schedule, company: company, frequency: "monthly", period_rule: "manual", pay_date_rule: "manual",
        pay_date_offset_days: nil, effective_on: Date.new(2026, 12, 6))
      old = regular(Date.new(2026, 11, 29), Date.new(2026, 12, 5), Date.new(2026, 12, 10))
      month = regular(Date.new(2026, 12, 6), Date.new(2026, 12, 31), Date.new(2027, 1, 5))
      old.update_columns(company_pay_schedule_id: weekly.id)
      month.update_columns(company_pay_schedule_id: monthly.id)

      in_company do
        expect(Timekeeping::FinalPayRules.regular_payday(company.id, separated_on, company_pay_schedule_id: weekly.id)).to eq(month.pay_date)
        expect(Timekeeping::FinalPayRules.regular_payday(company.id, separated_on, company_pay_schedule_id: monthly.id)).to eq(month.pay_date)
      end
    end
  end

  describe "disputes with nothing conceded" do
    let(:guam) { Time.find_zone!("Pacific/Guam") }
    let!(:rehearsal) do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
      rehearse!(ana, calculated_final_run!(ana)).rehearsal
    end

    def call(name, **args)
      in_company { service.public_send(name, rehearsal_id: rehearsal.id, employee_id: rehearsal.employee_id, **args) }
    end

    def notices!
      %w[worker director_of_labor].each do |recipient|
        call(:record_notice!, recipient: recipient, recorded_at: guam.local(2026, 12, 14, 10).iso8601, reference: "Letter #{recipient}")
      end
    end

    let(:resolution) { { resolution_kind: "determined_not_owed", note: "Nothing further is owed after review", reference: "Case 56" } }

    it "resolves a $0-conceded dispute after both notices without a fabricated conceded payment" do
      call(:open_dispute!, total_claimed_cents: 50_000, conceded_amount_cents: 0, unconditional: true)
      expect(rehearsal.reload.missing_dispute_steps).to eq(%w[worker_notice director_of_labor_notice])
      notices!
      expect(rehearsal.reload.missing_dispute_steps).to be_empty
      presented = Timekeeping::FinalPayRehearsal.present(rehearsal)["dispute"]
      expect(presented["compliance"]).to include("missing" => [], "complete" => true)

      error = begin
        call(:record_conceded_payment!, amount_cents: 0, method: "paper_check", delivered_at: guam.local(2026, 12, 14, 12).iso8601,
          reference: "CHK-0", unconditional: true)
      rescue described_class::Error => e
        e
      end
      expect(error.code).to eq("no_conceded_wages")

      resolved = call(:resolve!, **resolution)
      expect(resolved).to have_attributes(status: "resolved", conceded_delivered_at: nil, conceded_amount_cents: 0)
    end

    it "still needs both notices before a $0-conceded dispute resolves" do
      call(:open_dispute!, total_claimed_cents: 50_000, conceded_amount_cents: 0, unconditional: true)
      error = begin
        call(:resolve!, **resolution)
      rescue described_class::Error => e
        e
      end
      expect(error.details["missing"]).to eq(%w[worker_notice director_of_labor_notice])
    end

    it "keeps requiring the conceded payment whenever something was conceded" do
      call(:open_dispute!, total_claimed_cents: 100_000, conceded_amount_cents: 1, unconditional: true)
      notices!
      error = begin
        call(:resolve!, **resolution)
      rescue described_class::Error => e
        e
      end
      expect(error.code).to eq("dispute_compliance_incomplete")
      expect(error.details["missing"]).to eq([ "conceded_wages_paid" ])
    end
  end

  describe "future notice evidence" do
    let(:guam) { Time.find_zone!("Pacific/Guam") }

    it "refuses a dispute notice recorded for a time that has not happened" do
      approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: weekdays)
      separate!(ana)
      rehearsal = rehearse!(ana, calculated_final_run!(ana)).rehearsal
      in_company do
        service.open_dispute!(rehearsal_id: rehearsal.id, employee_id: ana.id, total_claimed_cents: 100_000, conceded_amount_cents: 80_000, unconditional: true)
        expect { service.record_notice!(rehearsal_id: rehearsal.id, employee_id: ana.id, recipient: "worker", recorded_at: guam.local(2026, 12, 21).iso8601, reference: "Letter 1") }
          .to raise_error(described_class::Error) { |error| expect(error.code).to eq("notice_in_future") }
      end
    end
  end
end
