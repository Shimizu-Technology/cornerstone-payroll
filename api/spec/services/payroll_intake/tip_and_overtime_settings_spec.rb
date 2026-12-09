# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Track C B7: per-company tip and overtime intake settings" do
  let(:organization) { create(:organization) }
  let(:staff) { create(:user, organization: organization, company: company, role: "admin") }
  let(:company) { create(:company, organization: organization, payroll_intake_source_types: [ "spike_email" ]) }
  let(:pay_period) do
    create(
      :pay_period,
      company: company,
      start_date: Date.new(2026, 6, 14),
      end_date: Date.new(2026, 6, 27),
      pay_date: Date.new(2026, 7, 3),
      status: "draft"
    )
  end
  let!(:employee) { create(:employee, company: company, first_name: "Alice", last_name: "Barista", pay_rate: 15.00) }
  let!(:workweek) do
    CompanyWorkweek.create!(
      company: company,
      starts_on_weekday: 0,
      starts_at_minutes: 0,
      timezone: "Pacific/Guam",
      effective_on: Date.new(2026, 1, 1),
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: staff,
      confirmed_at: Time.current,
      notes: "Confirmed workweek"
    )
  end
  let!(:tax_config) do
    config = create(:annual_tax_config, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES, tax_year: 2026)
    create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 8600)
    config
  end
  let(:detected_period) { { start_date: "2026-06-14", end_date: "2026-06-27" } }

  def create_profile!(tips_default: "already_paid_out", overtime_mode: "weekly_split", workweek_alignment: "aligned", intake_adapter: "spike_email", effective_on: Date.new(2026, 1, 1))
    options = OperatingProfileCatalog.default_options
    options["tips"]["default"] = tips_default
    options["overtime"]["mode"] = overtime_mode
    options["workweek"]["alignment"] = workweek_alignment
    ClientOperatingProfile.create!(
      company: company,
      effective_on: effective_on,
      ends_on: nil,
      version: 1,
      offering: "payroll_service",
      hours_source: "intake_adapter",
      intake_adapter: intake_adapter,
      client_portal_enabled: false,
      employee_portal_enabled: false,
      options: options,
      reason: "Test settings"
    )
  end

  describe "PayrollIntake::EffectiveSettings defaults and precedence" do
    it "reproduces today's defaults for MoSa and Spike when no operating profile is persisted" do
      dual = create(:company, organization: organization, payroll_intake_source_types: %w[mosa_revel spike_email])

      mosa = PayrollIntake::EffectiveSettings.for(company: dual, source_type: "mosa_revel")
      expect(mosa).to have_attributes(
        tips_default: "paid_in_check",
        overtime_mode: "source_reports",
        workweek_alignment: "warn_if_offset",
        source: "adapter_descriptor"
      )

      spike = PayrollIntake::EffectiveSettings.for(company: dual, source_type: "spike_email")
      expect(spike).to have_attributes(
        tips_default: "already_paid_out",
        overtime_mode: "weekly_split",
        workweek_alignment: "aligned",
        source: "adapter_descriptor"
      )
    end

    it "prefers an effective persisted ClientOperatingProfile over company_intake_settings and descriptor defaults" do
      company.update!(payroll_intake_settings: {
        "spike_email" => { "tips_default" => "paid_in_check", "overtime_mode" => "total_as_regular_warn_over_80" }
      })
      from_company = PayrollIntake::EffectiveSettings.for(company: company, pay_period: pay_period, source_type: "spike_email")
      expect(from_company).to have_attributes(
        tips_default: "paid_in_check",
        overtime_mode: "total_as_regular_warn_over_80",
        source: "company_intake_settings"
      )

      create_profile!(tips_default: "already_paid_out", overtime_mode: "source_reports", workweek_alignment: "warn_if_offset")
      from_profile = PayrollIntake::EffectiveSettings.for(company: company, pay_period: pay_period, source_type: "spike_email")
      expect(from_profile).to have_attributes(
        tips_default: "already_paid_out",
        overtime_mode: "source_reports",
        workweek_alignment: "warn_if_offset",
        source: "operating_profile"
      )
    end

    it "keeps the client's saved tip treatment when the profile describes another file format, but not its overtime rules" do
      company.update!(payroll_intake_source_types: %w[spike_email cornerstone_workbook])
      create_profile!(tips_default: "already_paid_out", overtime_mode: "total_as_regular_warn_over_80", intake_adapter: "spike_email")

      workbook = PayrollIntake::EffectiveSettings.for(company: company, pay_period: pay_period, source_type: "cornerstone_workbook")
      expect(workbook).to have_attributes(tips_default: "already_paid_out", overtime_mode: "weekly_split", source: "operating_profile_tips")

      company.update!(payroll_intake_settings: { "cornerstone_workbook" => { "tips_default" => "paid_in_check" } })
      overridden = PayrollIntake::EffectiveSettings.for(company: company, pay_period: pay_period, source_type: "cornerstone_workbook")
      expect(overridden).to have_attributes(tips_default: "paid_in_check", source: "company_intake_settings")
    end

    it "takes the client's reported overtime from the hours workbook on semimonthly and monthly schedules" do
      company.update!(payroll_intake_source_types: %w[spike_email cornerstone_workbook])
      create_profile!(tips_default: "paid_in_check", overtime_mode: "weekly_split", intake_adapter: "spike_email")
      expectations = { "weekly" => "weekly_split", "biweekly" => "weekly_split", "semimonthly" => "source_reports", "monthly" => "source_reports" }

      expectations.each do |frequency, overtime_mode|
        company.update!(pay_frequency: frequency)
        alignment = overtime_mode == "source_reports" ? "warn_if_offset" : "aligned"
        workbook = PayrollIntake::EffectiveSettings.for(company: company, on: Date.new(2026, 7, 31), source_type: "cornerstone_workbook")
        expect(workbook).to have_attributes(overtime_mode: overtime_mode, workweek_alignment: alignment), frequency
        # Other formats keep their own default.
        spike = PayrollIntake::EffectiveSettings.for(company: company, on: Date.new(2026, 7, 31), source_type: "spike_email")
        expect(spike.overtime_mode).to eq("weekly_split")
      end

      # The pay period's own schedule wins over the company's frequency.
      company.update!(pay_frequency: "biweekly")
      schedule = create(:company_pay_schedule, company: company, effective_on: Date.new(2026, 7, 1), confirmed_by: staff)
      semi_period = create(:pay_period, company: company, company_pay_schedule: schedule, start_date: Date.new(2026, 7, 16),
        end_date: Date.new(2026, 7, 31), pay_date: Date.new(2026, 8, 5), status: "draft")
      expect(PayrollIntake::EffectiveSettings.for(company: company, pay_period: semi_period, source_type: "cornerstone_workbook"))
        .to have_attributes(overtime_mode: "source_reports", workweek_alignment: "warn_if_offset")
    end

    it "picks the workbook's overtime from the schedule in effect on the period's first day, like the workweek check" do
      company.update!(pay_frequency: "biweekly", payroll_intake_source_types: %w[cornerstone_workbook])
      create(:company_pay_schedule, company: company, frequency: "semimonthly", effective_on: Date.new(2026, 7, 20), confirmed_by: staff)

      # A Jul 16–31 period starts before the semimonthly schedule takes effect.
      template_view = PayrollIntake::EffectiveSettings.for(company: company, on: Date.new(2026, 7, 31),
        period_start: Date.new(2026, 7, 16), source_type: "cornerstone_workbook")
      expect(PayrollIntake::WorkweekEvidence.pay_frequency_for(company: company, start_date: Date.new(2026, 7, 16))).to eq("biweekly")
      expect(template_view.overtime_mode).to eq("weekly_split")

      # Without a start date it falls back to the end date, as before.
      end_view = PayrollIntake::EffectiveSettings.for(company: company, on: Date.new(2026, 7, 31), source_type: "cornerstone_workbook")
      expect(end_view.overtime_mode).to eq("source_reports")
    end

    it "uses period totals when a semimonthly workbook profile has no saved overtime choice" do
      company.update!(pay_frequency: "semimonthly", payroll_intake_source_types: %w[cornerstone_workbook])
      profile = create_profile!(intake_adapter: "cornerstone_workbook")
      profile.update!(options: { "tips" => { "default" => "already_paid_out" } })

      settings = PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook")
      expect(settings).to have_attributes(overtime_mode: "source_reports", workweek_alignment: "warn_if_offset",
        tips_default: "already_paid_out", source: "operating_profile")
      expect(profile.reload.options).to eq("tips" => { "default" => "already_paid_out" })

      profile.update!(options: { "workweek" => { "alignment" => "aligned" } })
      expect(PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook"))
        .to have_attributes(overtime_mode: "source_reports", workweek_alignment: "aligned")

      company.update!(payroll_intake_settings: { "cornerstone_workbook" => { "overtime_mode" => "weekly_split" } })
      expect(PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook"))
        .to have_attributes(overtime_mode: "weekly_split", workweek_alignment: "aligned")
    end

    it "keeps an explicit workbook overtime setting on a semimonthly schedule, and the workweek check still refuses one that doesn't fit" do
      company.update!(pay_frequency: "semimonthly", payroll_intake_source_types: %w[cornerstone_workbook],
        payroll_intake_settings: { "cornerstone_workbook" => { "overtime_mode" => "weekly_split" } })
      semi_period = create(:pay_period, company: company, start_date: Date.new(2026, 7, 16), end_date: Date.new(2026, 7, 31),
        pay_date: Date.new(2026, 8, 5), status: "draft")

      settings = PayrollIntake::EffectiveSettings.for(company: company, pay_period: semi_period, source_type: "cornerstone_workbook")
      expect(settings).to have_attributes(overtime_mode: "weekly_split", workweek_alignment: "aligned", source: "company_intake_settings")
      expect do
        PayrollIntake::WorkweekEvidence.new(pay_period: semi_period, allow_misaligned: settings.allow_misaligned_workweek?,
          overtime_mode: settings.overtime_mode, workweek_alignment: settings.workweek_alignment).capture!
      end.to raise_error(ArgumentError, /Use source-reported overtime for semimonthly pay periods/)
    end

    it "keeps other formats' own tip defaults: a MoSa profile's paid in check doesn't reach a Spike email import" do
      company.update!(payroll_intake_source_types: %w[mosa_revel spike_email cornerstone_workbook], payroll_intake_primary_portal_source: "mosa_revel")
      create_profile!(tips_default: "paid_in_check", intake_adapter: "mosa_revel")

      spike = PayrollIntake::EffectiveSettings.for(company: company, pay_period: pay_period, source_type: "spike_email")
      expect(spike).to have_attributes(tips_default: "already_paid_out", source: "adapter_descriptor")
      workbook = PayrollIntake::EffectiveSettings.for(company: company, pay_period: pay_period, source_type: "cornerstone_workbook")
      expect(workbook).to have_attributes(tips_default: "paid_in_check", source: "operating_profile_tips")
    end

    it "lets the workbook's own YES/NO win over the inherited tip default" do
      company.update!(payroll_intake_source_types: %w[spike_email cornerstone_workbook])
      create_profile!(tips_default: "already_paid_out", intake_adapter: "spike_email")
      employee = create(:employee, company: company)
      adapter = PayrollIntake::Adapters::CornerstoneWorkbook.new(pay_period: pay_period, company: company)
      row = ->(paid) { { row_number: 2, employee_id: employee.id, raw_employee_id: employee.id.to_s, week1_hours: BigDecimal("10"), week2_hours: BigDecimal("10"), tips: BigDecimal("50"), tips_already_paid: paid } }

      rows = adapter.normalize(extracted_rows: [ row.call(nil), row.call(false), row.call(true) ])[:rows]
      expect(rows.map { |result| result[:tips_paid_out] }).to eq([ BigDecimal("50"), BigDecimal("0"), BigDecimal("50") ])
      expect(rows.map { |result| result.dig(:source_payload, "tip_treatment_source") }).to eq(%w[operating_profile_tips row_override row_override])
    end

    it "honors already paid out saved on a manual-hours profile, but not its backfilled paid-in-check default" do
      company.update!(payroll_intake_source_types: %w[spike_email cornerstone_workbook])
      profile = create_profile!(tips_default: "already_paid_out")
      profile.update_columns(hours_source: "manual", intake_adapter: nil)
      expect(PayrollIntake::EffectiveSettings.for(company: company, pay_period: pay_period, source_type: "cornerstone_workbook").tips_default).to eq("already_paid_out")

      profile.update_columns(options: profile.options.deep_merge("tips" => { "default" => "paid_in_check" }))
      # The backfilled default is not a choice: the workbook uses its own default.
      workbook = PayrollIntake::EffectiveSettings.for(company: company, pay_period: pay_period, source_type: "cornerstone_workbook")
      expect(workbook).to have_attributes(tips_default: "paid_in_check", source: "adapter_descriptor")
    end

    it "validates tips_default, overtime_mode, workweek_alignment, and rejects unknown keys on Company" do
      company.payroll_intake_settings = { "spike_email" => { "tips_default" => "invalid_mode" } }
      expect(company).not_to be_valid
      expect(company.errors[:payroll_intake_settings].join).to include("tips_default")

      company.payroll_intake_settings = { "spike_email" => { "overtime_mode" => "magic" } }
      expect(company).not_to be_valid
      expect(company.errors[:payroll_intake_settings].join).to include("overtime_mode")

      company.payroll_intake_settings = { "spike_email" => { "unknown_key" => true } }
      expect(company).not_to be_valid
      expect(company.errors[:payroll_intake_settings].join).to include("unknown spike_email setting")
    end

    it "ignores a persisted manual-hours operating profile with a blank intake_adapter (M4)" do
      options = OperatingProfileCatalog.default_options
      options["tips"]["default"] = "paid_in_check"
      ClientOperatingProfile.create!(
        company: company,
        effective_on: Date.new(2026, 1, 1),
        ends_on: nil,
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        intake_adapter: nil,
        client_portal_enabled: false,
        employee_portal_enabled: false,
        options: options,
        reason: "Manual baseline"
      )

      effective = PayrollIntake::EffectiveSettings.for(company: company, pay_period: pay_period, source_type: "spike_email")
      expect(effective).to have_attributes(
        tips_default: "already_paid_out",
        overtime_mode: "weekly_split",
        workweek_alignment: "aligned",
        source: "adapter_descriptor"
      )
    end
  end

  describe "M1: 29 CFR 778.104 workweek alignment enforcement for computed overtime modes" do
    let(:misaligned_period) do
      # Sunday workweek (starts_on_weekday: 0), pay period Wed Jun 17 – Tue Jun 30, 2026.
      # Legal week Jun 21–27 has 60h (40/40 if split by halves = 0 OT instead of 20 OT).
      create(
        :pay_period,
        company: company,
        start_date: Date.new(2026, 6, 17),
        end_date: Date.new(2026, 6, 30),
        pay_date: Date.new(2026, 7, 3),
        status: "draft"
      )
    end

    it "rejects warn_if_offset combined with any computed overtime mode on Company and ClientOperatingProfile" do
      %w[weekly_split daily_records total_as_regular_warn_over_80].each do |computed_mode|
        company.payroll_intake_settings = {
          "spike_email" => { "overtime_mode" => computed_mode, "workweek_alignment" => "warn_if_offset" }
        }
        expect(company).not_to be_valid
        expect(company.errors[:payroll_intake_settings].join).to include("29 CFR 778.104")

        options = OperatingProfileCatalog.default_options
        options["overtime"]["mode"] = computed_mode
        options["workweek"]["alignment"] = "warn_if_offset"
        profile = ClientOperatingProfile.new(
          company: company,
          effective_on: Date.new(2026, 1, 1),
          version: 1,
          offering: "payroll_service",
          hours_source: "intake_adapter",
          intake_adapter: "spike_email",
          client_portal_enabled: false,
          employee_portal_enabled: false,
          options: options
        )
        expect(profile).not_to be_valid
        expect(profile.errors[:options].join).to include("29 CFR 778.104")
      end
    end

    it "refuses a misaligned Wed Jun 17 - Tue Jun 30 period for every computed overtime mode even if warn_if_offset is passed" do
      %w[weekly_split daily_records total_as_regular_warn_over_80].each do |computed_mode|
        evidence = PayrollIntake::WorkweekEvidence.new(
          pay_period: misaligned_period,
          allow_misaligned: true,
          overtime_mode: computed_mode,
          workweek_alignment: "warn_if_offset"
        )
        expect { evidence.capture! }.to raise_error(ArgumentError, /begin on the confirmed legal workweek start day/)
      end

      source_reported = PayrollIntake::WorkweekEvidence.new(
        pay_period: misaligned_period,
        overtime_mode: "source_reports",
        workweek_alignment: "warn_if_offset"
      ).capture!
      expect(source_reported["aligned_with_pay_period"]).to be(false)
      expect(source_reported["legal_week_starts"]).to eq(%w[2026-06-21 2026-06-28])

      aligned_source_reported = PayrollIntake::WorkweekEvidence.new(
        pay_period: misaligned_period,
        overtime_mode: "source_reports",
        workweek_alignment: "aligned"
      )
      expect { aligned_source_reported.capture! }.to raise_error(ArgumentError, /begin on the confirmed legal workweek start day/)
    end

    it "blocks previewing a misaligned Wed Jun 17 - Tue Jun 30 period with 60h in legal week Jun 21-27 under weekly_split" do
      text = <<~EMAIL
        Pay period: 06/17/2026 - 06/30/2026
        Employee,Week 1 Hours,Week 2 Hours,Week 1 Tips,Week 2 Tips
        Alice Barista,40,40,20.00,20.00
      EMAIL
      expect do
        PayrollIntake::PreviewService.new(
          pay_period: misaligned_period, source_type: "spike_email", pasted_text: text, actor: staff
        ).call
      end.to raise_error(ArgumentError, /begin on the confirmed legal workweek start day/)
    end
  end

  describe "tips.default and per-row override" do
    it "seeds tips_paid_out from the company setting and lets an explicit row value win with evidence" do
      create_profile!(tips_default: "paid_in_check", overtime_mode: "weekly_split")
      bob = create(:employee, company: company, first_name: "Bob", last_name: "Roaster", pay_rate: 16.00)

      result = PayrollIntake::Adapters::SpikeEmail.new(pay_period: pay_period, company: company).normalize(
        detected_period: detected_period,
        extracted_rows: [
          { employee_name: employee.full_name, week1_hours: 40, week2_hours: 40, total_tips: 100.25 },
          { employee_name: bob.full_name, week1_hours: 40, week2_hours: 40, total_tips: 50.50, tips_already_paid: true }
        ]
      )

      expect(result.dig(:evidence, "tip_treatment")).to eq("default" => "paid_in_check", "source" => "operating_profile")
      alice_row, bob_row = result.fetch(:rows)
      expect(alice_row).to include(reported_tips: 100.25, tips_paid_out: 0.0)
      expect(alice_row[:source_payload]).to include("resolved_tip_treatment" => "paid_in_check", "tip_treatment_source" => "operating_profile")
      expect(bob_row).to include(reported_tips: 50.50, tips_paid_out: 50.50)
      expect(bob_row[:source_payload]).to include("resolved_tip_treatment" => "already_paid_out", "tip_treatment_source" => "row_override")
    end

    it "allows an explicit row override to mark tips paid in check when company default is already_paid_out" do
      result = PayrollIntake::Adapters::SpikeEmail.new(pay_period: pay_period, company: company).normalize(
        detected_period: detected_period,
        extracted_rows: [
          { employee_name: employee.full_name, week1_hours: 40, week2_hours: 40, total_tips: 75.00, tips_already_paid: false }
        ]
      )

      row = result.fetch(:rows).sole
      expect(row[:reported_tips]).to be_a(BigDecimal).and eq(BigDecimal("75.00"))
      expect(row[:tips_paid_out]).to be_a(BigDecimal).and eq(BigDecimal("0.00"))
      expect(row[:week1_tips]).to be_a(BigDecimal)
      expect(row[:week2_tips]).to be_a(BigDecimal)
      expect(row[:source_payload]).to include("resolved_tip_treatment" => "paid_in_check", "tip_treatment_source" => "row_override")
    end

    it "keeps the configured default and warns when tips_already_paid is an unrecognized string" do
      create_profile!(tips_default: "paid_in_check", overtime_mode: "weekly_split")
      result = PayrollIntake::Adapters::SpikeEmail.new(pay_period: pay_period, company: company).normalize(
        detected_period: detected_period,
        extracted_rows: [
          { employee_name: employee.full_name, week1_hours: 40, week2_hours: 40, total_tips: 75.00, tips_already_paid: "unknown" }
        ]
      )

      row = result.fetch(:rows).sole
      expect(row[:reported_tips]).to eq(BigDecimal("75.00"))
      expect(row[:tips_paid_out]).to eq(BigDecimal("0.00"))
      expect(row[:warnings].pluck(:code)).to include("invalid_tip_treatment_override")
      expect(row[:source_payload]).to include(
        "resolved_tip_treatment" => "paid_in_check",
        "tip_treatment_source" => "operating_profile"
      )
    end

    it "never honors per-row tips_already_paid from AI-extracted rows (L1)" do
      ai_extractor = instance_double(
        PayrollIntake::AiExtractor,
        call: {
          detected_period: detected_period,
          rows: [
            {
              "employee_name" => employee.full_name,
              "week1_hours" => 40,
              "week2_hours" => 40,
              "total_tips" => 75.00,
              "tips_already_paid" => false,
              "confidence" => 0.95
            }
          ],
          warnings: []
        }
      )
      allow(PayrollIntake::AiExtractor).to receive(:new).and_return(ai_extractor)

      preview = PayrollIntake::PreviewService.new(
        pay_period: pay_period,
        source_type: "spike_email",
        pasted_text: "unstructured email text requiring AI extraction",
        actor: staff
      ).call

      row = preview.fetch(:session).rows.sole
      expect(row.reported_tips).to eq(BigDecimal("75.00"))
      expect(row.tips_paid_out).to eq(BigDecimal("75.00"))
      expect(row.source_payload).to include(
        "resolved_tip_treatment" => "already_paid_out",
        "tip_treatment_source" => "adapter_descriptor"
      )
    end
  end

  describe "overtime.mode = total_as_regular_warn_over_80" do
    before do
      create_profile!(tips_default: "already_paid_out", overtime_mode: "total_as_regular_warn_over_80")
    end

    it "treats total-only hours <= 80 as regular without a blocking error and applies cleanly" do
      text = <<~EMAIL
        Pay period: 06/14/2026 - 06/27/2026
        Employee,Total Hours,Week 1 Tips,Week 2 Tips
        Alice Barista,74.50,40.00,35.00
      EMAIL
      preview = PayrollIntake::PreviewService.new(
        pay_period: pay_period, source_type: "spike_email", pasted_text: text, actor: staff
      ).call
      session = preview.fetch(:session)
      row = session.rows.sole

      expect(session.evidence_snapshot.dig("intake_settings", "overtime_mode")).to eq("total_as_regular_warn_over_80")
      expect(row).to have_attributes(
        regular_hours: BigDecimal("74.50"),
        overtime_hours: BigDecimal("0.00"),
        reported_tips: BigDecimal("75.00"),
        tips_paid_out: BigDecimal("75.00"),
        status: "ready"
      )
      expect(row.errors_payload).to be_empty
      expect(row.warnings_payload).to be_empty

      apply = PayrollIntake::ApplyService.new(
        session: session,
        row_overrides: [ { id: row.id, disposition: "included", employee_id: employee.id } ],
        actor: staff
      ).call
      expect(apply[:errors]).to be_empty
      expect(pay_period.payroll_items.find_by!(employee: employee)).to have_attributes(
        hours_worked: BigDecimal("74.50"),
        overtime_hours: BigDecimal("0.00")
      )
    end

    it "warns when total-only hours exceed 80 without a weekly breakdown and applies once acknowledged" do
      text = <<~EMAIL
        Pay period: 06/14/2026 - 06/27/2026
        Employee,Total Hours,Week 1 Tips,Week 2 Tips
        Alice Barista,84.25,40.00,35.00
      EMAIL
      preview = PayrollIntake::PreviewService.new(
        pay_period: pay_period, source_type: "spike_email", pasted_text: text, actor: staff
      ).call
      session = preview.fetch(:session)
      row = session.rows.sole

      expect(row.errors_payload).to be_empty
      expect(row.warnings_payload.pluck("code")).to include("hours_exceed_period_threshold")
      expect(row).to have_attributes(
        regular_hours: BigDecimal("84.25"),
        overtime_hours: BigDecimal("0.00"),
        status: "needs_review"
      )

      apply = PayrollIntake::ApplyService.new(
        session: session,
        row_overrides: [ { id: row.id, disposition: "included", employee_id: employee.id } ],
        actor: staff,
        acknowledge_warnings: true
      ).call
      expect(apply[:errors]).to be_empty
      expect(pay_period.payroll_items.find_by!(employee: employee)).to have_attributes(
        hours_worked: BigDecimal("84.25"),
        overtime_hours: BigDecimal("0.00")
      )
    end

    it "allows moving overtime up on apply but rejects reducing overtime in warn-over-80 mode (M2)" do
      text = <<~EMAIL
        Pay period: 06/14/2026 - 06/27/2026
        Employee,Total Hours,Week 1 Tips,Week 2 Tips
        Alice Barista,85.00,40.00,35.00
      EMAIL
      session = PayrollIntake::PreviewService.new(
        pay_period: pay_period, source_type: "spike_email", pasted_text: text, actor: staff
      ).call.fetch(:session)
      row = session.rows.sole

      upward = PayrollIntake::ApplyService.new(
        session: session,
        row_overrides: [
          { id: row.id, disposition: "included", employee_id: employee.id, regular_hours: 80.0, overtime_hours: 5.0 }
        ],
        actor: staff,
        acknowledge_warnings: true
      ).call
      expect(upward[:errors]).to be_empty
      expect(pay_period.payroll_items.find_by!(employee: employee)).to have_attributes(
        hours_worked: BigDecimal("80.00"),
        overtime_hours: BigDecimal("5.00")
      )

      # Now supersede the applied session and start with explicit 80 reg / 5 OT to verify reducing OT is rejected.
      session.mark_superseded!(actor: staff)
      session_with_ot = PayrollIntakeSession.create!(
        company: company,
        pay_period: pay_period,
        source_type: "spike_email",
        source_label: "Spike Coffee Roasters email",
        import_hash: SecureRandom.hex(32),
        parser_version: "spike_email:v3",
        package_id: SecureRandom.uuid,
        package_revision: 2,
        package_schema_version: PayrollIntakeSession::PACKAGE_SCHEMA_VERSION,
        status: "previewed",
        evidence_snapshot: {
          "workweek" => PayrollIntake::WorkweekEvidence.new(pay_period: pay_period, overtime_mode: "total_as_regular_warn_over_80").capture!,
          "intake_settings" => { "overtime_mode" => "total_as_regular_warn_over_80" }
        },
        created_by: staff
      )
      ot_row = session_with_ot.rows.create!(
        position: 0,
        source_employee_name: employee.full_name,
        employee: employee,
        regular_hours: 80,
        overtime_hours: 5,
        reported_tips: 20,
        tips_paid_out: 20,
        status: "ready"
      )
      downward = PayrollIntake::ApplyService.new(
        session: session_with_ot,
        row_overrides: [
          { id: ot_row.id, disposition: "included", employee_id: employee.id, regular_hours: 85.0, overtime_hours: 0.0 }
        ],
        actor: staff
      ).call
      expect(downward[:applied]).to be_empty
      expect(downward[:errors].sole.fetch(:error)).to match(/Overtime hours cannot be reduced/)
    end

    it "warns when any single week exceeds 40h via weekly or daily data even if total <= 80h, and documents limits (L2)" do
      weekly_result = PayrollIntake::Adapters::SpikeEmail.new(pay_period: pay_period, company: company).normalize(
        detected_period: detected_period,
        extracted_rows: [
          { employee_name: employee.full_name, week1_hours: 45, week2_hours: 30, total_hours: 75, total_tips: 40 }
        ]
      )
      weekly_row = weekly_result.fetch(:rows).sole
      expect(weekly_row).to include(regular_hours: 70.0, overtime_hours: 5.0)
      expect(weekly_row[:warnings].pluck(:code)).to include("single_week_exceeds_40_hours")

      daily_result = PayrollIntake::Adapters::SpikeEmail.new(pay_period: pay_period, company: company).normalize(
        detected_period: detected_period,
        extracted_rows: [
          {
            employee_name: employee.full_name,
            total_hours: 75,
            total_tips: 40,
            daily_hours: [
              { date: "2026-06-15", hours: 15 },
              { date: "2026-06-16", hours: 15 },
              { date: "2026-06-17", hours: 15 },
              { date: "2026-06-22", hours: 15 },
              { date: "2026-06-23", hours: 15 }
            ]
          }
        ]
      )
      daily_row = daily_result.fetch(:rows).sole
      expect(daily_row[:warnings].pluck(:code)).to include("single_week_exceeds_40_hours")
      expect(OperatingProfileCatalog.find("overtime.mode").effect).to include("Total as regular (warn over 80 hours) cannot detect weekly overtime when a biweekly total is 80 hours or less")
    end

    it "warns when explicit zero overtime accompanies above-threshold hours, while keeping positive overtime splits clear" do
      adapter = PayrollIntake::Adapters::SpikeEmail.new(pay_period: pay_period, company: company)

      zero_ot_row = adapter.normalize(
        detected_period: detected_period,
        extracted_rows: [
          { employee_name: employee.full_name, total_hours: 90, regular_hours: 90, overtime_hours: 0, total_tips: 40 }
        ]
      ).fetch(:rows).sole
      expect(zero_ot_row[:warnings].pluck(:code)).to include("hours_exceed_period_threshold")
      expect(zero_ot_row[:status]).to eq("needs_review")

      positive_ot_row = adapter.normalize(
        detected_period: detected_period,
        extracted_rows: [
          { employee_name: employee.full_name, total_hours: 90, regular_hours: 80, overtime_hours: 10, total_tips: 40 }
        ]
      ).fetch(:rows).sole
      expect(positive_ot_row[:warnings].pluck(:code)).not_to include("hours_exceed_period_threshold")
      expect(positive_ot_row).to include(regular_hours: 80.0, overtime_hours: 10.0, status: "ready")
    end
  end

  describe "overtime.mode = source_reports on semimonthly schedule" do
    it "derives missing regular hours from total - overtime without overpaying and rejects overtime > total" do
      create_profile!(tips_default: "paid_in_check", overtime_mode: "source_reports", workweek_alignment: "warn_if_offset")
      adapter = PayrollIntake::Adapters::SpikeEmail.new(pay_period: pay_period, company: company)

      derived = adapter.normalize(
        detected_period: detected_period,
        extracted_rows: [
          { employee_name: employee.full_name, total_hours: 45, overtime_hours: 5, total_tips: 20 }
        ]
      ).fetch(:rows).sole
      expect(derived).to include(regular_hours: 40.0, overtime_hours: 5.0, validation_errors: [])

      complete = adapter.normalize(
        detected_period: detected_period,
        extracted_rows: [
          { employee_name: employee.full_name, regular_hours: 40, overtime_hours: 5, total_tips: 20 }
        ]
      ).fetch(:rows).sole
      expect(complete).to include(regular_hours: 40.0, overtime_hours: 5.0, validation_errors: [])

      excessive = adapter.normalize(
        detected_period: detected_period,
        extracted_rows: [
          { employee_name: employee.full_name, total_hours: 4, overtime_hours: 5, total_tips: 20 }
        ]
      ).fetch(:rows).sole
      expect(excessive[:validation_errors].pluck(:code)).to include("overtime_exceeds_total")

      weekly_only = adapter.normalize(
        detected_period: detected_period,
        extracted_rows: [
          { employee_name: employee.full_name, week1_hours: 45, week2_hours: 35, total_tips: 20 }
        ]
      ).fetch(:rows).sole
      expect(weekly_only[:validation_errors].pluck(:code)).to include("incomplete_source_overtime_split")
      expect(weekly_only[:status]).to eq("needs_review")
    end

    it "previews and applies semimonthly pay periods with source-reported overtime cleanly" do
      company.update!(pay_frequency: "semimonthly")
      create_profile!(tips_default: "paid_in_check", overtime_mode: "source_reports", workweek_alignment: "warn_if_offset")
      semi_period = create(
        :pay_period,
        company: company,
        start_date: Date.new(2026, 7, 16),
        end_date: Date.new(2026, 7, 31),
        pay_date: Date.new(2026, 8, 5),
        status: "draft"
      )
      ai_extractor = instance_double(
        PayrollIntake::AiExtractor,
        call: {
          detected_period: { start_date: "2026-07-16", end_date: "2026-07-31" },
          rows: [
            {
              "employee_name" => employee.full_name,
              "regular_hours" => 80,
              "overtime_hours" => 4.5,
              "total_hours" => 84.5,
              "total_tips" => 50,
              "confidence" => 0.98
            }
          ],
          warnings: []
        }
      )
      allow(PayrollIntake::AiExtractor).to receive(:new).and_return(ai_extractor)

      session = PayrollIntake::PreviewService.new(
        pay_period: semi_period,
        source_type: "spike_email",
        pasted_text: "Semimonthly hours summary",
        actor: staff
      ).call.fetch(:session)
      row = session.rows.sole
      expect(row).to have_attributes(
        regular_hours: BigDecimal("80.00"),
        overtime_hours: BigDecimal("4.50"),
        reported_tips: BigDecimal("50.00"),
        tips_paid_out: BigDecimal("0.00")
      )

      applied = PayrollIntake::ApplyService.new(
        session: session,
        row_overrides: [ { id: row.id, disposition: "included", employee_id: employee.id } ],
        actor: staff
      ).call
      expect(applied[:errors]).to be_empty
      expect(semi_period.payroll_items.find_by!(employee: employee)).to have_attributes(
        hours_worked: BigDecimal("80.00"),
        overtime_hours: BigDecimal("4.50"),
        reported_tips: BigDecimal("50.00"),
        tips_paid_out: BigDecimal("0.00")
      )
    end
  end

  describe "weekly pay frequency reconciliation on apply" do
    it "rejects nonzero week2 overrides on a weekly pay period instead of zeroing employee hours" do
      company.update!(pay_frequency: "weekly")
      weekly_period = create(
        :pay_period,
        company: company,
        start_date: Date.new(2026, 6, 14),
        end_date: Date.new(2026, 6, 20),
        pay_date: Date.new(2026, 6, 26),
        status: "draft"
      )
      session = PayrollIntakeSession.create!(
        company: company,
        pay_period: weekly_period,
        source_type: "spike_email",
        source_label: "Spike Coffee Roasters email",
        import_hash: SecureRandom.hex(32),
        parser_version: "spike_email:v3",
        package_id: SecureRandom.uuid,
        package_revision: 1,
        package_schema_version: PayrollIntakeSession::PACKAGE_SCHEMA_VERSION,
        status: "previewed",
        evidence_snapshot: {
          "workweek" => PayrollIntake::WorkweekEvidence.new(pay_period: weekly_period, overtime_mode: "weekly_split").capture!,
          "intake_settings" => { "overtime_mode" => "weekly_split" }
        },
        created_by: staff
      )
      row = session.rows.create!(
        position: 0,
        source_employee_name: employee.full_name,
        employee: employee,
        week1_hours: 45,
        week2_hours: 0,
        regular_hours: 40,
        overtime_hours: 5,
        reported_tips: 20,
        tips_paid_out: 20,
        status: "ready"
      )

      rejected = PayrollIntake::ApplyService.new(
        session: session,
        row_overrides: [
          { id: row.id, disposition: "included", employee_id: employee.id, week1_hours: 0, week2_hours: 45, regular_hours: 0, overtime_hours: 0 }
        ],
        actor: staff
      ).call
      expect(rejected[:applied]).to be_empty
      expect(rejected[:errors].sole.fetch(:error)).to match(/Week 2 hours cannot be nonzero/)
    end
  end

  describe "overtime.mode = daily_records" do
    it "buckets daily hours by the confirmed legal workweek and splits each week at 40 hours" do
      create_profile!(tips_default: "already_paid_out", overtime_mode: "daily_records")

      result = PayrollIntake::Adapters::SpikeEmail.new(pay_period: pay_period, company: company).normalize(
        detected_period: detected_period,
        extracted_rows: [
          {
            employee_name: employee.full_name,
            total_hours: 83,
            total_tips: 30,
            daily_hours: [
              { date: "2026-06-15", hours: 10 },
              { date: "2026-06-16", hours: 10 },
              { date: "2026-06-17", hours: 10 },
              { date: "2026-06-18", hours: 13 },
              { date: "2026-06-22", hours: 10 },
              { date: "2026-06-23", hours: 10 },
              { date: "2026-06-24", hours: 10 },
              { date: "2026-06-25", hours: 10 }
            ]
          }
        ]
      )
      row = result.fetch(:rows).sole
      expect(row).to include(regular_hours: 80.0, overtime_hours: 3.0, validation_errors: [])
    end

    it "recomputes daily_hours on apply and rejects overrides that drop legal overtime (M2)" do
      create_profile!(tips_default: "already_paid_out", overtime_mode: "daily_records")
      daily_hours = [
        { "date" => "2026-06-15", "hours" => 15 },
        { "date" => "2026-06-16", "hours" => 15 },
        { "date" => "2026-06-17", "hours" => 15 }
      ]
      session = PayrollIntakeSession.create!(
        company: company,
        pay_period: pay_period,
        source_type: "spike_email",
        source_label: "Spike Coffee Roasters email",
        import_hash: SecureRandom.hex(32),
        parser_version: "spike_email:v3",
        package_id: SecureRandom.uuid,
        package_revision: 1,
        package_schema_version: PayrollIntakeSession::PACKAGE_SCHEMA_VERSION,
        status: "previewed",
        evidence_snapshot: {
          "workweek" => PayrollIntake::WorkweekEvidence.new(pay_period: pay_period, overtime_mode: "daily_records").capture!,
          "intake_settings" => { "overtime_mode" => "daily_records" }
        },
        created_by: staff
      )
      row = session.rows.create!(
        position: 0,
        source_employee_name: employee.full_name,
        employee: employee,
        regular_hours: 40,
        overtime_hours: 5,
        reported_tips: 30,
        tips_paid_out: 30,
        status: "ready",
        source_payload: { "daily_hours" => daily_hours }
      )

      rejected = PayrollIntake::ApplyService.new(
        session: session,
        row_overrides: [
          { id: row.id, disposition: "included", employee_id: employee.id, regular_hours: 45.0, overtime_hours: 0.0 }
        ],
        actor: staff
      ).call
      expect(rejected[:applied]).to be_empty
      expect(rejected[:errors].sole.fetch(:error)).to match(/legal daily-workweek calculation/)

      applied = PayrollIntake::ApplyService.new(
        session: session,
        row_overrides: [
          { id: row.id, disposition: "included", employee_id: employee.id, regular_hours: 40.0, overtime_hours: 5.0 }
        ],
        actor: staff
      ).call
      expect(applied[:errors]).to be_empty
      expect(pay_period.payroll_items.find_by!(employee: employee)).to have_attributes(
        hours_worked: BigDecimal("40.00"),
        overtime_hours: BigDecimal("5.00")
      )
    end

    it "rejects negative or nonnumeric daily hours, keeps explicit zero valid, and turns unparseable dates into row errors" do
      create_profile!(tips_default: "already_paid_out", overtime_mode: "daily_records")
      adapter = PayrollIntake::Adapters::SpikeEmail.new(pay_period: pay_period, company: company)

      invalid_row = adapter.normalize(
        detected_period: detected_period,
        extracted_rows: [
          {
            employee_name: employee.full_name,
            total_tips: 20,
            daily_hours: [
              { date: "2026-06-15", hours: 15 },
              { date: "2026-06-16", hours: 15 },
              { date: "2026-06-17", hours: 15 },
              { date: "2026-06-18", hours: -5 },
              { date: "2026-06-19", hours: "abc" },
              { date: "not-a-date", hours: 4 }
            ]
          }
        ]
      ).fetch(:rows).sole
      expect(invalid_row[:validation_errors].pluck(:code)).to include("invalid_daily_hours", "daily_hours_out_of_period")
      expect(invalid_row[:overtime_hours]).to eq(5.0)

      zero_row = adapter.normalize(
        detected_period: detected_period,
        extracted_rows: [
          {
            employee_name: employee.full_name,
            total_hours: 8,
            total_tips: 20,
            daily_hours: [
              { date: "2026-06-15", hours: 8 },
              { date: "2026-06-16", hours: 0 }
            ]
          }
        ]
      ).fetch(:rows).sole
      expect(zero_row[:validation_errors]).to be_empty
      expect(zero_row).to include(regular_hours: 8.0, overtime_hours: 0.0)
    end

    it "uses daily_records at apply even when weekly fields are also present, matching preview" do
      create_profile!(tips_default: "already_paid_out", overtime_mode: "daily_records")
      daily_hours = [
        { "date" => "2026-06-15", "hours" => 15 },
        { "date" => "2026-06-16", "hours" => 15 },
        { "date" => "2026-06-17", "hours" => 15 },
        { "date" => "2026-06-22", "hours" => 15 },
        { "date" => "2026-06-23", "hours" => 20 }
      ]
      ai_extractor = instance_double(
        PayrollIntake::AiExtractor,
        call: {
          detected_period: detected_period,
          rows: [
            {
              "employee_name" => employee.full_name,
              "week1_hours" => 40,
              "week2_hours" => 40,
              "total_hours" => 80,
              "total_tips" => 25,
              "daily_hours" => daily_hours,
              "confidence" => 0.98
            }
          ],
          warnings: []
        }
      )
      allow(PayrollIntake::AiExtractor).to receive(:new).and_return(ai_extractor)

      session = PayrollIntake::PreviewService.new(
        pay_period: pay_period,
        source_type: "spike_email",
        pasted_text: "Daily hours with summary totals",
        actor: staff
      ).call.fetch(:session)
      row = session.rows.sole
      expect(row).to have_attributes(regular_hours: BigDecimal("75.00"), overtime_hours: BigDecimal("5.00"))

      applied = PayrollIntake::ApplyService.new(
        session: session,
        row_overrides: [ { id: row.id, disposition: "included", employee_id: employee.id } ],
        actor: staff
      ).call
      expect(applied[:errors]).to be_empty
      expect(pay_period.payroll_items.find_by!(employee: employee)).to have_attributes(
        hours_worked: BigDecimal("75.00"),
        overtime_hours: BigDecimal("5.00")
      )
    end
  end
end
