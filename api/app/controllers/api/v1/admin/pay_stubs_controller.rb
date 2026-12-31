# frozen_string_literal: true

require "pdf/reader"

module Api
  module V1
    module Admin
      class PayStubsController < BaseController
        rescue_from PayrollComponentMirrors::AmbiguousHistoryError, PayrollInsuranceComponents::AmbiguousHistoryError do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end

        before_action :set_payroll_item, only: [ :show, :generate, :download ]
        before_action :require_statement_activity, only: [ :generate, :download ]

        # GET /api/v1/admin/pay_stubs/:payroll_item_id
        # Get pay stub info (not the PDF itself)
        def show
          existing_key, = find_current_archive
          document = EmployeeDocument.posted_by_payroll_item(@payroll_item.company_id, [ @payroll_item.id ])[@payroll_item.id]

          render json: {
            pay_stub: {
              payroll_item_id: @payroll_item.id,
              employee_name: @payroll_item.employee.full_name,
              pay_period: @payroll_item.pay_period.period_description,
              # The date the stub prints (the check's own date, else the run's).
              pay_date: effective_pay_date(@payroll_item),
              net_pay: @payroll_item.net_pay,
              corrected: document&.correction_label? || false,
              generated: existing_key.present?,
              storage_key: existing_key || storage_key
            }
          }
        end

        # POST /api/v1/admin/pay_stubs/:payroll_item_id/generate
        # Generate and store the PDF
        def generate
          # Generate PDF
          generator = PayStubGenerator.new(@payroll_item)
          pdf_data = generator.generate

          # Store in R2 (if configured)
          if r2_configured?
            storage = R2StorageService.new
            storage.upload(storage_key, pdf_data, content_type: "application/pdf")
          end

          render json: {
            pay_stub: {
              payroll_item_id: @payroll_item.id,
              employee_name: @payroll_item.employee.full_name,
              generated: true,
              storage_key: storage_key,
              message: r2_configured? ? "PDF generated and stored" : "PDF generated (storage not configured)"
            }
          }
        rescue R2StorageService::UploadError => e
          render json: { error: e.message }, status: :service_unavailable
        end

        # GET /api/v1/admin/pay_stubs/:payroll_item_id/download
        # Download the PDF (generate on-the-fly or from storage)
        def download
          # Try to get from storage first
          # The delivery method can be changed for an unissued committed run.
          # A previously stored PDF may still name the old method or check.
          # Older stored statements may contain accountant-only review notes.
          # Non-taxable statements need the reconciled payment summary too.
          # Regenerate affected history while preserving other archived PDFs.
          statement = PayrollStatementYtdBreakdown.new(@payroll_item)
          if r2_configured? && @payroll_item.payment_delivery_method.blank? && @payroll_item.net_pay.to_d.positive? &&
              statement.review_warnings.empty? && statement.other_pay.empty?
            _key, pdf_data = find_current_archive(include_bytes: true)
          end

          # Generate fresh if not in storage
          if pdf_data.nil?
            generator = PayStubGenerator.new(@payroll_item)
            pdf_data = generator.generate
          end

          send_data pdf_data,
                    filename: "paystub_#{@payroll_item.employee.last_name}_#{effective_pay_date(@payroll_item)}.pdf",
                    type: "application/pdf",
                    disposition: "attachment"
        end

        # POST /api/v1/admin/pay_stubs/batch_generate
        # Generate pay stubs for all employees in a pay period
        def batch_generate
          pay_period = PayPeriod.find(params[:pay_period_id])

          unless pay_period.company_id == current_company_id
            return render json: { error: "Pay period not found" }, status: :not_found
          end

          results = { success: [], errors: [] }

          all_items = pay_period.payroll_items
                                .financially_reportable.reportable
                                .includes(:payroll_item_earnings, :payroll_item_field_entries, { payroll_item_deductions: :deduction_type, loan_schedule_lines: :employee_loan, employee: :department, pay_period: :company })
                                .to_a
          eligible_items = all_items.select { |item| EarningsStatementEligibility.printable?(item) }
          skipped_count = all_items.count - eligible_items.count

          eligible_items.each do |item|
            begin
              generator = PayStubGenerator.new(item)
              pdf_data = generator.generate

              if r2_configured?
                storage = R2StorageService.new
                key = pay_stub_key(item)
                storage.upload(key, pdf_data, content_type: "application/pdf")
              end

              results[:success] << {
                payroll_item_id: item.id,
                employee_name: item.employee.full_name
              }
            rescue StandardError => e
              results[:errors] << {
                payroll_item_id: item.id,
                employee_name: item.employee.full_name,
                error: e.message
              }
            end
          end

          render json: {
            pay_period_id: pay_period.id,
            total: all_items.count,
            generated: results[:success].count,
            skipped: skipped_count,
            errors: results[:errors].count,
            results: results
          }
        end

        # POST /api/v1/admin/pay_stubs/batch_pdf
        # Generate one plain-paper PDF containing all or selected pay stubs for a pay period.
        def direct_deposit_stubs_pdf
          batch_pdf
        end

        def batch_pdf
          deposit_only = action_name == "direct_deposit_stubs_pdf"
          non_check_only = ActiveModel::Type::Boolean.new.cast(params[:non_check_only])
          pay_period = PayPeriod.find(params[:pay_period_id])

          unless pay_period.company_id == current_company_id
            return render json: { error: "Pay period not found" }, status: :not_found
          end

          @pay_period = pay_period

          unless pay_period.committed?
            return render json: { error: "Pay stubs are only available for committed pay periods" }, status: :unprocessable_entity
          end

          requested_ids = Array(params[:payroll_item_ids]).compact_blank.map(&:to_i).uniq
          base_items = pay_period.payroll_items.reportable
                                 .includes(:payroll_item_earnings, :payroll_item_field_entries, { payroll_item_deductions: :deduction_type, loan_schedule_lines: :employee_loan, employee: :department, pay_period: :company })

          skipped_count = 0

          if requested_ids.any?
            selected_items = base_items.where(id: requested_ids).to_a

            if selected_items.size != requested_ids.size
              return render json: { error: "One or more selected pay stubs were not found" }, status: :not_found
            end

            voided_items = selected_items.reject(&:payroll_included?)
            if voided_items.any?
              names = voided_items.map { |item| item.employee&.full_name || "Payroll item ##{item.id}" }.to_sentence
              return render json: {
                error: "Reversed payroll does not have printable pay stubs",
                details: "Remove #{names} from the selection and try again."
              }, status: :unprocessable_entity
            end

            unpaid_items = selected_items.reject { |item| EarningsStatementEligibility.printable?(item) }
            if unpaid_items.any?
              names = unpaid_items.map { |item| item.employee&.full_name || "Payroll item ##{item.id}" }.to_sentence
              return render json: {
                error: "Selected employees have no earnings-statement activity in this pay period",
                details: "Remove #{names} from the selection and try again."
              }, status: :unprocessable_entity
            end

            if deposit_only
              invalid_deposit_items = selected_items.reject do |item|
                item.effective_payment_delivery_method == "direct_deposit" && item.net_pay.to_d.positive?
              end
              if invalid_deposit_items.any?
                names = invalid_deposit_items.map { |item| item.employee&.full_name || "Payroll item ##{item.id}" }.to_sentence
                return render json: {
                  error: "Select only direct-deposit employees with a positive payment",
                  details: "Remove #{names} from this selection and try again. To include paper checks or statement-only records, use all earnings statements."
                }, status: :unprocessable_entity
              end
            end

            items = selected_items
          else
            all_items = base_items.financially_reportable.reportable.to_a
            items = all_items.select do |item|
              EarningsStatementEligibility.printable?(item) && (!deposit_only || (item.effective_payment_delivery_method == "direct_deposit" && item.net_pay.to_d.positive?))
            end
            skipped_count = all_items.count - items.count
          end

          if non_check_only
            separate_items = items.select { |item| EarningsStatementEligibility.separate_statement?(item) }
            skipped_count += items.size - separate_items.size
            items = separate_items
          end

          items = items.sort_by { |item| [ item.employee&.last_name.to_s.downcase, item.employee&.first_name.to_s.downcase, item.id ] }

          if items.empty?
            return render json: { error: deposit_only ? "No direct-deposit stubs found for this pay period" : "No pay stubs found for this pay period" }, status: :unprocessable_entity
          end

          @printed_items = items
          combined_pdf = combine_pdfs(items.lazy.map { |item| PayStubGenerator.new(item).generate })
          response.set_header("X-Pay-Stubs-Generated", items.count.to_s)
          response.set_header("X-Pay-Stubs-Skipped", skipped_count.to_s)
          pay_date = pay_period.pay_date&.strftime("%Y-%m-%d") || "undated"
          filename_prefix = if non_check_only
            requested_ids.any? ? "selected_non_check_statements" : "non_check_statements"
          elsif deposit_only
            requested_ids.any? ? "selected_direct_deposit_stubs" : "direct_deposit_stubs"
          else
            requested_ids.any? ? "selected_paystubs" : "paystubs"
          end

          send_data combined_pdf,
            type: "application/pdf",
            disposition: "attachment",
            filename: "#{filename_prefix}_#{pay_date}.pdf"
        rescue ActiveRecord::RecordNotFound
          render json: { error: "Pay period not found" }, status: :not_found
        rescue LoadError
          render json: {
            error: "Batch pay stub PDF requires the combine_pdf gem. Please install it or contact your administrator."
          }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/pay_stubs/employee/:employee_id
        # List all pay stubs for an employee
        def employee_stubs
          employee = Employee.find(params[:employee_id])

          unless employee.company_id == current_company_id
            return render json: { error: "Employee not found" }, status: :not_found
          end

          items = employee.payroll_items
                         .includes(:pay_period)
                         .financially_reportable.reportable
                         .where(pay_periods: {
                           id: PayPeriod.reportable_committed
                                        .where(company_id: employee.company_id)
                                        .select(:id)
                         })
                         .newest_printed_first
                         .limit(params[:limit] || 12).to_a
          documents = EmployeeDocument.posted_by_payroll_item(employee.company_id, items.map(&:id))

          render json: {
            employee: {
              id: employee.id,
              name: employee.full_name
            },
            pay_stubs: items.map do |item|
              {
                payroll_item_id: item.id,
                pay_period: item.pay_period.period_description,
                pay_date: effective_pay_date(item),
                net_pay: item.net_pay,
                corrected: documents[item.id]&.correction_label? || false,
                storage_key: pay_stub_key(item)
              }
            end
          }
        end

        private

        def audit_pay_period_id
          @pay_period&.id || @payroll_item&.pay_period_id
        end

        # Whose stubs are in the file: record ids and a count, never amounts.
        def audit_record_metadata(_record)
          return {} unless document_response?

          items = @printed_items || [ @payroll_item ].compact
          { payroll_item_ids: items.map(&:id), people_count: items.size,
            employee_name: (items.first.employee&.full_name if items.one?) }.compact
        end

        def set_payroll_item
          @payroll_item = PayrollItem.reportable.includes(:payroll_item_earnings, :payroll_item_field_entries, { payroll_item_deductions: :deduction_type, employee: :department, pay_period: :company }).find(params[:payroll_item_id] || params[:id])

          unless @payroll_item.pay_period.company_id == current_company_id
            render json: { error: "Payroll item not found" }, status: :not_found
          end
        end

        def require_statement_activity
          return if EarningsStatementEligibility.printable?(@payroll_item)

          render json: {
            error: !@payroll_item.payroll_included? ? "Reversed payroll does not have a current earnings statement" : "This payroll record has no earnings-statement activity"
          }, status: :unprocessable_entity
        end

        def effective_pay_date(item)
          item.check_date || item.pay_period.pay_date
        end

        def check_date_overridden?(item)
          item.check_date.present? && item.check_date != item.pay_period.pay_date
        end

        def storage_key
          pay_stub_key(@payroll_item)
        end

        def pay_stub_key(item)
          StagingStoragePolicy.new_key(production_pay_stub_key(item))
        end

        def production_pay_stub_key(item)
          pay_date = effective_pay_date(item)
          year = pay_date.year
          "paystubs/#{year}/company_#{item.company_id}/employee_#{item.employee_id}/payroll_item_#{item.id}_pay_date_#{pay_date.strftime('%Y%m%d')}.pdf"
        end

        def unversioned_pay_stub_key(item)
          year = item.pay_period.pay_date.year
          pay_date = item.pay_period.pay_date.strftime("%Y%m%d")
          "paystubs/#{year}/company_#{item.company_id}/employee_#{item.employee_id}/payroll_item_#{item.id}_#{pay_date}.pdf"
        end

        def legacy_pay_stub_key(item)
          year = item.pay_period.pay_date.year
          pay_date = item.pay_period.pay_date.strftime("%Y%m%d")
          "paystubs/#{year}/#{item.employee_id}/paystub_#{pay_date}.pdf"
        end

        def versioned_storage_keys(item)
          [ pay_stub_key(item), production_pay_stub_key(item) ].uniq
        end

        def unversioned_storage_keys(item)
          return [] if check_date_overridden?(item)

          unversioned = unversioned_pay_stub_key(item)
          [ StagingStoragePolicy.new_key(unversioned), unversioned, legacy_pay_stub_key(item) ].uniq
        end

        # Returns [key, bytes] for the first current archived PDF, or [nil, nil].
        # Versioned keys encode the effective pay date in the key itself; unversioned
        # pre-patch keys must positively confirm their printed Pay Date row before
        # reuse so a stale archive cannot leak past a check-date reset or mask a
        # valid archive at a later fallback key.
        def find_current_archive(item = @payroll_item, storage: nil, include_bytes: false)
          return [ nil, nil ] unless r2_configured?

          storage ||= R2StorageService.new
          versioned_storage_keys(item).each do |key|
            next unless storage.exists?(key)

            bytes = include_bytes ? storage.download(key) : nil
            return [ key, bytes ] if !include_bytes || bytes.present?
          rescue StandardError
            next
          end

          unversioned_storage_keys(item).each do |key|
            next unless storage.exists?(key)

            bytes = storage.download(key)
            return [ key, bytes ] if archived_pdf_matches_effective_date?(bytes, item)
          rescue StandardError
            next
          end

          [ nil, nil ]
        rescue StandardError
          [ nil, nil ]
        end

        def existing_storage_key(item = @payroll_item, storage: nil)
          find_current_archive(item, storage: storage).first
        end

        # Pre-patch archives used the run-date key even when a check-date override
        # was active. Require a positive match on the pay-date row before reusing
        # any unversioned archive.
        def archived_pdf_matches_effective_date?(pdf_data, item)
          printed_date = extract_printed_pay_date(pdf_data, item)
          printed_date.present? && printed_date == effective_pay_date(item)
        end

        def extract_printed_pay_date(pdf_data, item)
          return nil if pdf_data.blank?

          period_label = DateRangeLabel.join(item.pay_period.start_date.strftime("%m/%d/%Y"), item.pay_period.end_date.strftime("%m/%d/%Y"))
          reader = PDF::Reader.new(StringIO.new(pdf_data))
          lines = PdfText.text(reader.page(1)).lines.map(&:rstrip).reject(&:empty?)
          header_start = lines.index { |line| line.strip == "EARNINGS STATEMENT" }
          body_lines = lines[(header_start ? header_start + 1 : 0)..]
          header_end = body_lines.index("EARNINGS") || body_lines.length
          header_lines = body_lines[0...header_end]

          # Column-0 labels start at the left margin; wrapped values in column 1
          # (e.g. multiline department or check number) are indented and ignored.
          period_index = header_lines.index { |line| line.match?(/\APay Period:\s+#{Regexp.escape(period_label)}\z/) }
          return nil unless period_index

          dates = header_lines.each_index.filter_map do |idx|
            line = header_lines[idx]
            [ idx, Date.strptime(line[/\d{2}\/\d{2}\/\d{4}/], "%m/%d/%Y") ] if line.match?(/\APay Date:\s+\d{2}\/\d{2}\/\d{4}\z/)
          end
          return nil unless dates.any? { |idx, _| idx > period_index }

          unique_dates = dates.map(&:last).uniq
          unique_dates.first if unique_dates.one?
        rescue PDF::Reader::MalformedPDFError, PDF::Reader::UnsupportedFeatureError, PDF::Reader::InvalidPageError,
               ArgumentError, Date::Error
          nil
        end

        def pay_stub_exists?
          existing_storage_key.present?
        end

        def combine_pdfs(pdf_binaries)
          require "combine_pdf"

          combined = CombinePDF.new
          pdf_binaries.each { |data| combined << CombinePDF.parse(data) }
          combined.to_pdf
        end

        def r2_configured?
          ENV["R2_ACCOUNT_ID"].present? &&
            ENV["R2_ACCESS_KEY_ID"].present? &&
            ENV["R2_SECRET_ACCESS_KEY"].present?
        end
      end
    end
  end
end
