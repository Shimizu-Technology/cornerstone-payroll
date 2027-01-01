# frozen_string_literal: true

require_relative "parity_helper"

module Parity
  # Manifest for the Track L serializer & PDF coverage guard (PLAN.md §13, #637).
  # Every API v1 controller (per routed action), presenter, serializer, or PDF
  # generator referencing payroll money figures (or delegating to one) must be
  # mapped to a real parity extractor class or explicitly documented as exempt.
  module SerializerCoverageManifest
    CONTROLLER_GLOB = "app/controllers/api/v1/**/*.rb"

    NON_CONTROLLER_GLOBS = [
      "app/services/**/*presenter*.rb",
      "app/services/**/*serializer*.rb",
      "app/serializers/**/*.rb",
      "app/services/**/*pdf*.rb",
      "app/services/**/*check_generator*.rb",
      "app/services/**/*pay_stub_generator*.rb",
      "app/services/w2_gu_official_copies.rb"
    ].freeze

    SCAN_GLOBS = ([ CONTROLLER_GLOB ] + NON_CONTROLLER_GLOBS).freeze

    MONEY_PATTERN = /\b(?:gross_pay|net_pay|withholding_tax|social_security_tax|medicare_tax|additional_withholding|additional_medicare_tax|retirement_payment|roth_retirement_payment|EmployeeStatements::Presenter|EmployeePayStatements::Presenter|PayStubGenerator|CheckGenerator|FirstHawaiianFourUpCheckGenerator|PayrollPreviewPdf|PayrollSummaryByEmployeePdfGenerator|TaxSummaryPdfGenerator|W2GuPdfGenerator|W2GuOfficialCopies)\b/

    def self.exempt_actions(controller_path, groups)
      groups.each_with_object({}) do |(reason, actions), acc|
        Array(actions).each { |action| acc["#{controller_path}##{action}"] = reason }
      end
    end

    # Presenters, serializers, and PDF generators covered by a real parity extractor.
    COVERED_SURFACES = {
      # Renders the certified payroll report's frozen snapshot only; figures tied to the snapshot and the committed paycheck in
      # spec/parity/wh347_pdf_parity_spec.rb.
      "app/services/certified_payroll/wh347_pdf.rb" => "Parity::Extractors::Wh347PdfExtractor",
      "app/services/check_generator.rb" => "Parity::Extractors::CheckStubPdfExtractor",
      "app/services/employee_pay_statements/presenter.rb" => "Parity::Extractors::AireApiExtractor",
      "app/services/employee_statements/presenter.rb" => "Parity::Extractors::EmployeeApiExtractor",
      "app/services/first_hawaiian_four_up_check_generator.rb" => "Parity::Extractors::FourUpCheckPdfExtractor",
      "app/services/pay_stub_generator.rb" => "Parity::Extractors::PayStubPdfExtractor",
      "app/services/payroll_preview_pdf.rb" => "Parity::Extractors::PayrollPreviewPdfExtractor",
      "app/services/payroll_summary_by_employee_pdf_generator.rb" => "Parity::Extractors::PayrollSummaryByEmployeePdfExtractor",
      "app/services/tax_summary_pdf_generator.rb" => "Parity::Extractors::TaxSummaryPdfExtractor",
      "app/services/w2_gu_official_copies.rb" => "Parity::Extractors::W2GuPdfExtractor"
    }.freeze

    # Non-controller surfaces explicitly outside the paycheck/report parity boundary.
    EXEMPT_SURFACES = {
      "app/services/form_941x/serializer.rb" => "Staff Form 941-X correction worksheet JSON (quarter-level Column 1-4 line amounts entered and verified by staff against the filed return; no per-employee paycheck figures)",
      "app/services/form_941x_worksheet_pdf_generator.rb" => "Staff Guam-adjusted Form 941-X worksheet PDF (quarter-level Column 1-4 amounts, Schedule B liabilities, and certifications entered and verified by staff; no calculated per-employee paycheck figures)",
      "app/services/deductions_contributions_report_pdf_generator.rb" => "Operational deductions/contributions workbook PDF (outside paycheck statement parity boundary)",
      "app/services/non_employee_check_generator.rb" => "Non-employee / FIT deposit vendor check PDF",
      "app/services/paycheck_history_pdf_generator.rb" => "QuickBooks-style paycheck history ledger PDF (outside paycheck statement parity boundary)",
      "app/services/payroll_register_pdf_generator.rb" => "Payroll register PDF (imported hours parity covered in spec/parity/imported_regular_hours_parity_spec.rb)",
      "app/services/payroll_run_receipts/pdf_generator.rb" => "Immutable run-level commit & approval receipt PDF (reconciled run totals verified against PayrollFinalRecordService in spec/services/payroll_run_receipts/generator_spec.rb; no per-employee paycheck figures)",
      "app/services/transmittal_log_pdf_generator.rb" => "Operational check transmittal cover sheet (print/handover log)",
      "app/services/w2_gu_pdf_generator.rb" => "Internal W-2GU summary worksheet PDF (official Copy B/C W-2GU PDF is covered via W2GuPdfExtractor)",
      "app/services/w2c_summary_pdf_generator.rb" => "Staff W-2c / W-3c correction summary PDF (staff-entered Previously Reported vs Correct Information deltas with masked SSNs; no calculated paycheck figures)",
      "app/services/w4_official_pdf.rb" => "Form W-4 election input PDF (additional_withholding is a W-4 election input, not a calculated paycheck result)"
    }.freeze

    # Entire operational/setup/import controllers outside the paycheck/report parity boundary.
    EXEMPT_CONTROLLERS = {
      "app/controllers/api/v1/admin/employee_bulk_imports_controller.rb" => "Admin employee bulk CSV import setup",
      "app/controllers/api/v1/admin/form_941x_corrections_controller.rb" => "Staff Form 941-X correction intake (Column 1 suggestions come from Form941GuAggregator, whose 941-GU endpoints carry the payroll parity boundary)",
      "app/controllers/api/v1/admin/employee_tax_forms_controller.rb" => "Admin W-2GU posting/mailing workflow (official PDFs covered via W2GuPdfExtractor)",
      "app/controllers/api/v1/admin/employee_w4_paper_entries_controller.rb" => "Admin paper Form W-4 election input setup (additional_withholding is a W-4 input, not a calculated paycheck result)",
      "app/controllers/api/v1/admin/historical_imports_controller.rb" => "Admin historical import ingestion/preview",
      "app/controllers/api/v1/admin/non_employee_checks_controller.rb" => "Non-employee / FIT deposit vendor checks",
      "app/controllers/api/v1/admin/pay_stubs_controller.rb" => "Admin pay stub PDF wrapper (delegates to PayStubGenerator, covered via PayStubPdfExtractor)",
      "app/controllers/api/v1/admin/payroll_final_records_controller.rb" => "Final record export wrapper",
      "app/controllers/api/v1/admin/payroll_go_live_controller.rb" => "Go-live parallel comparison setup",
      "app/controllers/api/v1/admin/payroll_imports_controller.rb" => "Legacy MoSa payroll intake import",
      "app/controllers/api/v1/admin/payroll_intake_imports_controller.rb" => "Universal payroll intake import",
      "app/controllers/api/v1/admin/payroll_items_controller.rb" => "Draft/edit payroll item mutations (committed view covered via PayPeriodsController#show)",
      "app/controllers/api/v1/admin/prior_provider_histories_controller.rb" => "Prior-provider onboarding wizard",
      "app/controllers/api/v1/admin/timecards_controller.rb" => "Timecard OCR import preview",
      "app/controllers/api/v1/admin/w2c_correction_batches_controller.rb" => "Staff W-2c / W-3c correction intake, furnishing tracker, and summary PDF (staff-entered correction values; suggestions delegate to W2GuAggregator, covered via StaffApiExtractor on reports#w2_gu)"
    }.freeze

    # Per-action parity extractor mapping for every covered API v1 controller.
    # Adding a new routed action to any covered controller fails the guard until
    # registered here or explicitly exempted in EXEMPT_CONTROLLER_ACTIONS.
    COVERED_CONTROLLER_ACTIONS = {
      "app/controllers/api/v1/admin/checks_controller.rb#batch_pdf" => "Parity::Extractors::FourUpCheckPdfExtractor",
      "app/controllers/api/v1/admin/checks_controller.rb#preview_pdf" => "Parity::Extractors::PayrollPreviewPdfExtractor",
      "app/controllers/api/v1/admin/checks_controller.rb#show" => "Parity::Extractors::CheckStubPdfExtractor",
      "app/controllers/api/v1/admin/employees_controller.rb#show" => "Parity::Extractors::StaffApiExtractor",
      "app/controllers/api/v1/admin/pay_periods_controller.rb#show" => "Parity::Extractors::StaffApiExtractor",
      # Returns the calculated pay run with paychecks; figures tied to #show and the saved paycheck in
      # spec/parity/add_usual_pay_parity_spec.rb.
      "app/controllers/api/v1/admin/pay_periods_controller.rb#add_usual_pay" => "Parity::Extractors::StaffApiExtractor",
      "app/controllers/api/v1/admin/reports_controller.rb#employee_pay_history" => "Parity::Extractors::StaffApiExtractor",
      "app/controllers/api/v1/admin/reports_controller.rb#payroll_summary_by_employee_pdf" => "Parity::Extractors::PayrollSummaryByEmployeePdfExtractor",
      "app/controllers/api/v1/admin/reports_controller.rb#tax_summary" => "Parity::Extractors::StaffApiExtractor",
      "app/controllers/api/v1/admin/reports_controller.rb#tax_summary_pdf" => "Parity::Extractors::TaxSummaryPdfExtractor",
      "app/controllers/api/v1/admin/reports_controller.rb#w2_gu" => "Parity::Extractors::StaffApiExtractor",
      "app/controllers/api/v1/admin/reports_controller.rb#w2_gu_copy_1_drt" => "Parity::Extractors::W2GuPdfExtractor",
      "app/controllers/api/v1/admin/reports_controller.rb#w2_gu_employee_copies" => "Parity::Extractors::W2GuPdfExtractor",
      "app/controllers/api/v1/admin/reports_controller.rb#w2_gu_mark_ready" => "Parity::Extractors::StaffApiExtractor",
      "app/controllers/api/v1/admin/reports_controller.rb#w2_gu_preflight" => "Parity::Extractors::StaffApiExtractor",
      "app/controllers/api/v1/admin/reports_controller.rb#ytd_summary" => "Parity::Extractors::StaffApiExtractor",
      "app/controllers/api/v1/admin/reports_controller.rb#ytd_summary_pdf" => "Parity::Extractors::YtdSummaryPdfExtractor",
      "app/controllers/api/v1/client/employees_controller.rb#show" => "Parity::Extractors::ClientApiExtractor",
      "app/controllers/api/v1/client/pay_periods_controller.rb#preview_pdf" => "Parity::Extractors::PayrollPreviewPdfExtractor",
      "app/controllers/api/v1/client/pay_periods_controller.rb#show" => "Parity::Extractors::ClientApiExtractor",
      "app/controllers/api/v1/client/pay_stubs_controller.rb#download" => "Parity::Extractors::PayStubPdfExtractor",
      "app/controllers/api/v1/client/pay_stubs_controller.rb#index" => "Parity::Extractors::ClientApiExtractor",
      "app/controllers/api/v1/client/reports_controller.rb#employee_pay_history" => "Parity::Extractors::ClientApiExtractor",
      "app/controllers/api/v1/client/reports_controller.rb#payroll_summary_by_employee_pdf" => "Parity::Extractors::PayrollSummaryByEmployeePdfExtractor",
      "app/controllers/api/v1/client/reports_controller.rb#tax_summary" => "Parity::Extractors::ClientApiExtractor",
      "app/controllers/api/v1/client/reports_controller.rb#tax_summary_pdf" => "Parity::Extractors::TaxSummaryPdfExtractor",
      "app/controllers/api/v1/client/reports_controller.rb#ytd_summary" => "Parity::Extractors::ClientApiExtractor",
      "app/controllers/api/v1/client/reports_controller.rb#ytd_summary_pdf" => "Parity::Extractors::YtdSummaryPdfExtractor",
      "app/controllers/api/v1/employee_portal/statements_controller.rb#index" => "Parity::Extractors::EmployeeApiExtractor",
      "app/controllers/api/v1/employee_portal/statements_controller.rb#pdf" => "Parity::Extractors::PayStubPdfExtractor",
      "app/controllers/api/v1/employee_portal/statements_controller.rb#show" => "Parity::Extractors::EmployeeApiExtractor",
      "app/controllers/api/v1/integrations/aire/worker_statements_controller.rb#index" => "Parity::Extractors::AireApiExtractor",
      "app/controllers/api/v1/integrations/aire/worker_statements_controller.rb#pdf" => "Parity::Extractors::PayStubPdfExtractor",
      "app/controllers/api/v1/integrations/aire/worker_statements_controller.rb#show" => "Parity::Extractors::AireApiExtractor"
    }.freeze

    EXEMPT_CONTROLLER_ACTIONS = {}.merge(
      exempt_actions("app/controllers/api/v1/admin/checks_controller.rb", {
        "Check printing workflow list/status/mutations" => %w[
          index issue_review confirm_direct_deposit_payment mark_all_delivered mark_all_printed mark_delivered mark_printed
          replace_check replace_preview reprint reverse_paycheck update_check_number void
        ],
        "Check number release returns the history event without paycheck figures" => %w[release_check_number],
        "Check stock calibration, alignment, and rehearsal preview utilities" => %w[
          alignment_test_pdf check_layout check_settings rehearsal_preview_pdf
          test_check_pdf update_check_settings update_next_check_number
        ]
      }),
      exempt_actions("app/controllers/api/v1/admin/employees_controller.rb", {
        "Employee directory list and CRUD/lifecycle mutations (profile parity covered via #show)" => %w[
          index create update destroy deactivate reactivate terminate
          cancel_scheduled_compensation resolve_configuration_review_item
          review_intake_exception transition_tax_classification
        ],
        "Shows one saved tax ID, recorded in the activity history; no paycheck figures" => %w[reveal_tax_id]
      }),
      exempt_actions("app/controllers/api/v1/admin/pay_periods_controller.rb", {
        "Pay period list, lifecycle transitions, draft mutations, and correction/approval workflows (committed figures covered via #show)" => %w[
          index create update destroy approve unapprove commit void run_payroll
          adopt_confirmed_workweek client_review comparison complete_rollback_review
          connect_corrected_hours correct_pay_date corrected_hours correction_history
          correction_preflight corrective_paycheck_preview corrective_paychecks
          create_correction_run generate_fit_check override_client_approval
          payroll_field_inputs prepare_promoted_payment promoted_payment_preview
          record_client_approval refresh_setup reopen_unpaid retry_stuck_job
          review_wage_warning supplemental_pay_periods supplemental_withholding_method
          save_worksheet_draft discard_worksheet_draft
        ],
        # docs/certified-payroll/CALCULATION_DESIGN.md §1.4 step 8: removes certified hours input; returns a count and the
        # pay period summary, no paycheck money figures.
        "Certified hours removal (input only; figures covered via #show)" => %w[discard_certified_hours]
      }),
      exempt_actions("app/controllers/api/v1/admin/reports_controller.rb", {
        "Dashboard summary and saved-document index" => %w[dashboard saved_documents],
        "Payroll register endpoints (imported hours parity covered in spec/parity/imported_regular_hours_parity_spec.rb)" => %w[
          payroll_register payroll_register_csv payroll_register_pdf payroll_register_xlsx
        ],
        "CSV/XLSX/tabular exports of covered JSON/PDF reports" => %w[
          employee_pay_history_csv employee_pay_history_pdf employee_pay_history_xlsx
          payroll_summary_by_employee_xlsx tax_summary_csv tax_summary_xlsx
          ytd_summary_csv ytd_summary_xlsx
        ],
        "Annual/employer/deduction/loan/retirement/paycheck-history/print-package operational reports" => %w[
          annual_payroll_summary annual_payroll_summary_csv annual_payroll_summary_pdf annual_payroll_summary_xlsx
          check_signoff_pdf check_signoff_preview check_signoff_sheet
          deductions_contributions_pdf deductions_contributions_xlsx
          employer_liability employer_liability_csv employer_liability_pdf employer_liability_xlsx
          full_print_package_pdf installment_loans_pdf installment_loans_xlsx
          paycheck_history_pdf paycheck_history_xlsx
          retirement_plans_pdf retirement_plans_xlsx
          transmittal_log_pdf transmittal_preview
        ],
        "Quarterly compliance, federal deposit schedule, 941-GU, 1099-NEC, 1096, W-3SS, and W-2GU auxiliary exports" => %w[
          confirm_federal_deposit_schedule_determination federal_deposit_schedule_determination
          second_review_federal_deposit_schedule_determination update_federal_deposit_schedule_determination
          form_1096_totals form_1099_nec form_1099_nec_csv form_1099_nec_payer_record
          form_1099_nec_pdf form_1099_nec_recipient_copies form_1099_nec_xlsx form_1099_pub1220
          form_941_gu form_941_gu_pdf form_941_gu_xlsx
          quarterly_compliance_packet quarterly_compliance_packet_form_941_pdf
          quarterly_compliance_packet_official_form_defaults quarterly_compliance_packet_official_form_download
          quarterly_compliance_packet_official_form_preview quarterly_compliance_packet_pdf
          quarterly_compliance_packet_schedule_b_pdf quarterly_compliance_packet_swica_ascii
          quarterly_compliance_packet_swica_pdf quarterly_compliance_packet_w1_pdf
          quarterly_compliance_packet_xlsx start_quarterly_compliance_packet_workflow
          update_quarterly_compliance_packet_task
          w2_gu_csv w2_gu_efw2 w2_gu_filing_readiness w2_gu_pdf w2_gu_xlsx w3ss_pdf
        ]
      }),
      exempt_actions("app/controllers/api/v1/client/employees_controller.rb", {
        "Client employee directory list and CRUD/lifecycle mutations (profile parity covered via #show)" => %w[
          index create update terminate rehire
        ]
      }),
      exempt_actions("app/controllers/api/v1/client/pay_periods_controller.rb", {
        "Client pay period list and review approval/change-request/take-back mutations (figures covered via #show and #preview_pdf)" => %w[
          index approve_review request_changes take_back_change_request
        ]
      }),
      exempt_actions("app/controllers/api/v1/client/reports_controller.rb", {
        "Client dashboard summary" => %w[dashboard],
        "Client payroll register endpoints" => %w[
          payroll_register payroll_register_csv payroll_register_pdf payroll_register_xlsx
        ],
        "Client CSV/XLSX/tabular exports of covered JSON/PDF reports" => %w[
          employee_pay_history_csv employee_pay_history_pdf employee_pay_history_xlsx
          payroll_summary_by_employee_xlsx tax_summary_csv tax_summary_xlsx
          ytd_summary_csv ytd_summary_xlsx
        ],
        "Client annual/employer/deduction/loan/retirement/paycheck-history/quarterly operational reports" => %w[
          annual_payroll_summary annual_payroll_summary_csv annual_payroll_summary_pdf annual_payroll_summary_xlsx
          deductions_contributions_pdf deductions_contributions_xlsx
          employer_liability employer_liability_csv employer_liability_pdf employer_liability_xlsx
          form_941_gu form_941_gu_pdf form_941_gu_xlsx
          installment_loans_pdf installment_loans_xlsx
          paycheck_history_pdf paycheck_history_xlsx
          quarterly_compliance_packet quarterly_compliance_packet_form_941_pdf
          quarterly_compliance_packet_pdf quarterly_compliance_packet_schedule_b_pdf
          quarterly_compliance_packet_swica_pdf quarterly_compliance_packet_w1_pdf
          quarterly_compliance_packet_xlsx
          retirement_plans_pdf retirement_plans_xlsx
        ]
      })
    ).freeze

    def self.covered_controller_paths
      COVERED_CONTROLLER_ACTIONS.keys.map { |entry| entry.split("#", 2).first }.uniq.sort
    end

    def self.routed_actions_by_controller
      Rails.application.routes.routes.each_with_object(Hash.new { |h, k| h[k] = [] }) do |route, acc|
        controller = route.defaults[:controller]
        action = route.defaults[:action]
        next unless controller&.start_with?("api/v1/") && action.present?

        acc["app/controllers/#{controller}_controller.rb"] << action
      end.transform_values { |actions| actions.uniq.sort }
    end
  end
end

RSpec.describe "Payroll money serializer and PDF coverage guard" do
  let(:manifest) { Parity::SerializerCoverageManifest }

  it "registers every presenter, serializer, and PDF generator that emits payroll money figures" do
    root = Rails.root
    found = manifest::NON_CONTROLLER_GLOBS.flat_map { |glob| root.glob(glob) }.uniq.filter_map do |path|
      rel = path.relative_path_from(root).to_s
      rel if path.read.match?(manifest::MONEY_PATTERN)
    end.sort

    registered = (manifest::COVERED_SURFACES.keys + manifest::EXEMPT_SURFACES.keys).sort
    unregistered = found - registered

    expect(unregistered).to be_empty,
      "New presenter/serializer/PDF generator(s) referencing payroll money figures are not registered in the data parity suite:\n" \
      "#{unregistered.map { |f| "  - #{f}" }.join("\n")}\n" \
      "Add an extractor + parity spec coverage in spec/parity/ or document an explicit exemption in #{__FILE__}."
  end

  it "registers every API v1 controller that references payroll money figures and enforces per-action coverage" do
    root = Rails.root
    found_controllers = root.glob(manifest::CONTROLLER_GLOB).filter_map do |path|
      rel = path.relative_path_from(root).to_s
      rel if path.read.match?(manifest::MONEY_PATTERN)
    end.sort

    known_controllers = (manifest.covered_controller_paths + manifest::EXEMPT_CONTROLLERS.keys).sort
    unregistered_controllers = found_controllers - known_controllers
    expect(unregistered_controllers).to be_empty,
      "New API v1 controller(s) referencing payroll money figures are not registered in the data parity suite:\n" \
      "#{unregistered_controllers.map { |f| "  - #{f}" }.join("\n")}"

    routed_by_controller = manifest.routed_actions_by_controller
    routed_covered_actions = manifest.covered_controller_paths.flat_map do |rel_path|
      routed_by_controller.fetch(rel_path, []).map { |action| "#{rel_path}##{action}" }
    end.sort

    registered_actions = (
      manifest::COVERED_CONTROLLER_ACTIONS.keys +
      manifest::EXEMPT_CONTROLLER_ACTIONS.keys
    ).sort
    unregistered_actions = routed_covered_actions - registered_actions

    expect(unregistered_actions).to be_empty,
      "New routed action(s) on covered payroll controllers are not registered in the data parity suite:\n" \
      "#{unregistered_actions.map { |a| "  - #{a}" }.join("\n")}\n" \
      "Add extractor coverage in COVERED_CONTROLLER_ACTIONS or document an explicit exemption in #{__FILE__}."
  end

  it "maps every covered surface and controller action to an existing parity extractor class" do
    manifest::COVERED_SURFACES.each do |rel_path, extractor_name|
      expect(Rails.root.join(rel_path)).to exist, "Missing covered surface file: #{rel_path}"
      extractor_class = Object.const_get(extractor_name)
      expect(extractor_class).to be_a(Class), "Expected #{extractor_name} for #{rel_path} to be a Class"
      expect(extractor_class.name).to start_with("Parity::Extractors::")
    end

    manifest::COVERED_CONTROLLER_ACTIONS.each do |entry, extractor_name|
      rel_path, _action = entry.split("#", 2)
      expect(Rails.root.join(rel_path)).to exist, "Missing covered controller file: #{rel_path}"
      extractor_class = Object.const_get(extractor_name)
      expect(extractor_class).to be_a(Class), "Expected #{extractor_name} for #{entry} to be a Class"
      expect(extractor_class.name).to start_with("Parity::Extractors::")
    end
  end

  it "does not retain stale files or stale controller actions in the parity manifest" do
    root = Rails.root
    all_files = manifest::COVERED_SURFACES.keys +
      manifest::EXEMPT_SURFACES.keys +
      manifest.covered_controller_paths +
      manifest::EXEMPT_CONTROLLERS.keys
    missing_files = all_files.uniq.reject { |rel| root.join(rel).exist? }
    expect(missing_files).to be_empty, "Stale parity manifest files: #{missing_files.inspect}"

    routed_by_controller = manifest.routed_actions_by_controller
    all_registered_actions = manifest::COVERED_CONTROLLER_ACTIONS.keys + manifest::EXEMPT_CONTROLLER_ACTIONS.keys
    stale_actions = all_registered_actions.reject do |entry|
      rel_path, action = entry.split("#", 2)
      routed_by_controller.fetch(rel_path, []).include?(action)
    end
    expect(stale_actions).to be_empty, "Stale parity manifest controller actions: #{stale_actions.inspect}"

    overlap = manifest::COVERED_CONTROLLER_ACTIONS.keys & manifest::EXEMPT_CONTROLLER_ACTIONS.keys
    expect(overlap).to be_empty, "Controller actions listed in both covered and exempt: #{overlap.inspect}"
  end
end
