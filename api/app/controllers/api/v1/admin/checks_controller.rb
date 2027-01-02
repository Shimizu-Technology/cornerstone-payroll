# frozen_string_literal: true

module Api
  module V1
    module Admin
      # Handles all check-printing operations for a committed pay period.
      #
      # Routes (nested under pay_periods):
      #   GET    /pay_periods/:pay_period_id/checks              → index
      #   POST   /pay_periods/:pay_period_id/checks/batch_pdf    → batch_pdf
      #   POST   /pay_periods/:pay_period_id/checks/mark_all_printed → mark_all_printed
      #   POST   /pay_periods/:pay_period_id/checks/mark_all_delivered → mark_all_delivered
      #   GET    /pay_periods/:pay_period_id/checks/issue_review       → issue_review
      #
      # Routes (nested under payroll_items):
      #   GET    /payroll_items/:payroll_item_id/check           → show (single PDF)
      #   POST   /payroll_items/:payroll_item_id/check/mark_printed → mark_printed
      #   POST   /payroll_items/:payroll_item_id/void            → void
      #   POST   /payroll_items/:payroll_item_id/reprint         → reprint
      #
      # Company-level:
      #   GET    /companies/:company_id/check_settings           → check_settings (show)
      #   PATCH  /companies/:company_id/check_settings           → update_check_settings
      #   GET    /companies/:company_id/alignment_test_pdf       → alignment_test_pdf
      #   PATCH  /companies/:company_id/next_check_number        → update_next_check_number
      class ChecksController < BaseController
        include RecentVerification
        CHECK_SETTINGS_SCALAR_PARAMS = %i[
          check_stock_type
          check_offset_x
          check_offset_y
          bank_name
          bank_address
          check_memo_template
          auto_create_fit_check
          printer_profile_lock_version
        ].freeze
        CHECK_SETTINGS_PARAM_KEYS = (CHECK_SETTINGS_SCALAR_PARAMS + [ :check_layout_config ]).freeze

        # The document-access audit is the sole write, including on a first read.
        skip_before_action :track_authenticated_user_activity, only: :preview_pdf

        before_action :set_pay_period,    only: [ :index, :issue_review, :preview_pdf, :rehearsal_preview_pdf, :batch_pdf, :mark_all_printed, :mark_all_delivered ]
        before_action :set_payroll_item,  only: [ :show, :mark_printed, :mark_delivered, :confirm_direct_deposit_payment, :void, :reverse_paycheck, :reprint, :update_check_number, :release_check_number, :replace_preview, :replace_check ]
        before_action :set_company,       only: [ :check_settings, :update_check_settings, :check_layout, :test_check_pdf, :alignment_test_pdf, :update_next_check_number ]

        # -----------------------------------------------------------------------
        # GET /api/v1/admin/pay_periods/:pay_period_id/checks
        # List all checks for a committed pay period.
        # -----------------------------------------------------------------------
        def index
          unless @pay_period.committed?
            return render json: { error: "Checks are only available for committed pay periods" }, status: :unprocessable_entity
          end

          items = CheckNumberReleaseHistory.with_check_history(@pay_period.payroll_items.reportable)
                             .includes(:time_tracking_entry_allocations, :aire_payroll_entry_acknowledgements, :time_tracking_manual_allocations, { check_events: :user }, employee: :department)
                             .left_outer_joins(:employee)
                             .order(Arel.sql("LOWER(employees.last_name), LOWER(employees.first_name), payroll_items.id"))

          loaded_items = items.to_a
          histories = CheckNumberReleaseHistory.for_items(loaded_items, company_id: @pay_period.company_id)
          if StaffRolePolicy.allowed?(current_user, :break_glass, company: @pay_period.company)
            retired = loaded_items.select { |item| item.check_number.present? && (@pay_period.voided? || item.payroll_reversed_at.present?) }
            release_reviews = CheckNumberRelease.previews(retired, pay_period: @pay_period)
          end
          packaged_numbers = CheckExposureHistory.packaged_numbers(company_id: @pay_period.company_id, checks: loaded_items)
          statement_items = @pay_period.payroll_items.financially_reportable.reportable
            .includes(:employee, :direct_deposit_payment_confirmation, :payroll_item_earnings, :payroll_item_deductions, :payroll_item_field_entries, :check_events, :aire_payroll_entry_acknowledgements, :time_tracking_manual_allocations)
            .select { |item| EarningsStatementEligibility.printable?(item) }
            .sort_by { |item| [ item.employee.last_name.to_s.downcase, item.employee.first_name.to_s.downcase, item.id ] }
          deposit_items = statement_items.select do |item|
            item.effective_payment_delivery_method == "direct_deposit" && item.net_pay.to_d.positive?
          end

          render json: {
            checks: loaded_items.map do |item|
              payload = check_item_json(item, packaged_numbers:)
              payload[:number_release] = histories[item.id] if histories.key?(item.id)
              payload[:number_release_review] = release_reviews[item.id] if release_reviews&.key?(item.id)
              payload
            end,
            direct_deposit_items: deposit_items.map do |item|
              { id: item.id, employee_id: item.employee_id, employee_name: item.employee.full_name, net_pay: item.net_pay.to_f,
                source_payment_blocker: source_payment_hold(item).first,
                source_payment_hold_code: source_payment_hold(item).last,
                payment_cancellation_sync: PaymentCancellationSyncState.for(item),
                payment_confirmation: item.direct_deposit_payment_confirmation && {
                  settled_on: item.direct_deposit_payment_confirmation.settled_on.iso8601,
                  bank_reference: item.direct_deposit_payment_confirmation.bank_reference,
                  confirmed_at: item.direct_deposit_payment_confirmation.created_at.iso8601
                } }
            end,
            earnings_statement_items: statement_items.map do |item|
              {
                id: item.id, employee_id: item.employee_id, employee_name: item.employee.full_name,
                gross_pay: item.gross_pay.to_f, total_deductions: item.total_deductions.to_f,
                net_pay: item.net_pay.to_f, payment_delivery_method: item.effective_payment_delivery_method,
                statement_only: !item.net_pay.to_d.positive?,
                payment_cancellation_sync: PaymentCancellationSyncState.for(item)
              }
            end,
            meta: {
              earnings_statement_count: statement_items.size,
              statement_only_count: statement_items.count { |item| !item.net_pay.to_d.positive? },
              total: loaded_items.size,
              direct_deposit_count: deposit_items.size,
              delivered: loaded_items.count { |i| i.check_status == "delivered" },
              prepared: loaded_items.count { |i| i.check_status == "prepared" },
              printed: loaded_items.count { |i| i.check_status == "printed" },
              unprinted: loaded_items.count { |i| i.check_status == "unprinted" },
              voided: loaded_items.count(&:voided),
              check_stock_type: @pay_period.company.check_stock_type,
              # Only with the payment hold rule on: the page then uses its
              # words and links for every hold, a time change included.
              **payment_hold_meta
            }
          }
        end

        # GET /pay_periods/:pay_period_id/checks/preview_pdf?part=checks|stubs|all_stubs
        def preview_pdf
          if @pay_period.correction_status == "voided"
            return render json: { error: "Voided pay runs cannot be previewed" }, status: :unprocessable_entity
          end
          unless @pay_period.status.in?(%w[calculated approved])
            return render json: { error: "Preview is only available for calculated or approved pay runs (this run is #{@pay_period.status})" }, status: :unprocessable_entity
          end

          # Render without holding the pay-period lock, so calculation and
          # approval aren't kept waiting on a large PDF. Then confirm under the
          # lock that the run and its review revision are unchanged before
          # recording the download.
          revision = current_preview_revision
          pdf = PayrollPreviewPdf.generate(pay_period: @pay_period,
            company: render_company_for(@pay_period.company), part: params[:part].presence)
          @pay_period.with_lock do
            unless @pay_period.status.in?(%w[calculated approved]) && @pay_period.correction_status != "voided" &&
                current_preview_revision&.id == revision&.id
              return render json: { error: "This payroll changed while the preview was being prepared. Download it again." }, status: :conflict
            end

            AuditLog.record!(user: current_user, company_id: @pay_period.company_id,
              action: "checks#preview_pdf", record_type: "PayPeriod", record_id: @pay_period.id,
              event_category: "document_access", ip_address: request.remote_ip, user_agent: request.user_agent,
              metadata: { pay_period_id: @pay_period.id, payroll_review_package_id: revision&.id,
                revision: revision&.revision || 0, part: params[:part].presence || "combined" })
          end
          prefix = @pay_period.company.name.to_s.gsub(/[^A-Za-z0-9]+/, "_").gsub(/\A_+|_+\z/, "").first(40).presence || "Payroll"
          part_token = params[:part].present? ? "_#{params[:part]}" : ""
          response.headers["Cache-Control"] = "private, no-store"
          send_data pdf, type: "application/pdf", disposition: "attachment",
            filename: "#{prefix}_PREVIEW_#{@pay_period.pay_date.iso8601}_rev#{revision&.revision || 0}#{part_token}.pdf"
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::ActiveRecordError
          render json: { error: "Could not record the preview download. Try again." }, status: :service_unavailable
        end

        # Read-only, VOID-marked proof for calculated or approved migration
        # rehearsals. This deliberately does not allocate check numbers, record
        # a print event, or make a rehearsal eligible for payment/commit.
        def rehearsal_preview_pdf
          unless @pay_period.company.practice_copy? && %w[calculated approved].include?(@pay_period.status)
            return render json: { error: "VOID check previews are only available for calculated or approved test payrolls" }, status: :unprocessable_entity
          end

          items = @pay_period.payroll_items
            .includes(:payroll_item_earnings, :payroll_item_field_entries,
              { payroll_item_deductions: :deduction_type, employee: :department, pay_period: :company })
            .not_voided.to_a
            .select { |item| item.effective_payment_delivery_method == "paper_check" && item.net_pay.to_d.positive? }
            .sort_by { |item| [ item.employee.last_name.to_s.downcase, item.employee.first_name.to_s.downcase, item.id ] }
          if items.empty?
            return render json: { error: "No positive-net paper checks are available in this rehearsal" }, status: :unprocessable_entity
          end

          render_company = render_company_for(@pay_period.company)
          pdf_data = if render_company.first_hawaiian_4up_checks?
            FirstHawaiianFourUpCheckGenerator.new(
              company: render_company, payroll_items: items,
              starting_slot: params[:starting_slot], rehearsal_preview: true
            ).generate
          else
            CheckGenerator.generate_rehearsal_batch(items, company: render_company)
          end

          response.headers["Cache-Control"] = "private, no-store"
          pay_date_token = @pay_period.pay_date&.strftime("%Y-%m-%d") || "undated"
          send_data pdf_data, type: "application/pdf", disposition: "attachment",
            filename: "void_rehearsal_checks_#{pay_date_token}.pdf"
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # POST /api/v1/admin/pay_periods/:pay_period_id/checks/batch_pdf
        # Generate a single merged PDF containing all checks for the period.
        # -----------------------------------------------------------------------
        def batch_pdf
          unless @pay_period.committed?
            return render json: { error: "Can only generate check PDF for committed pay periods" }, status: :unprocessable_entity
          end

          items = @pay_period.payroll_items
                             .includes(:payroll_item_earnings, :payroll_item_field_entries, { payroll_item_deductions: :deduction_type, employee: :department, pay_period: :company,
                               loan_schedule_lines: :employee_loan })
                             .with_check_number
                             .order(Arel.sql("check_number::integer ASC"))
                             .to_a

          # Skip $0 net pay checks unless they're voided (voided checks still print with watermark for traceability)
          printable_items = items.reject { |item| !item.voided? && item.net_pay.to_d <= 0 }

          if printable_items.empty?
            return render json: { error: "No checks to print for this pay period (all items have $0 net pay)" }, status: :unprocessable_entity
          end

          render_company = render_company_for(@pay_period.company)
          combined_pdf =
            if render_company.first_hawaiian_4up_checks?
              FirstHawaiianFourUpCheckGenerator.new(
                company: render_company,
                payroll_items: printable_items,
                starting_slot: params[:starting_slot]
              ).generate
            else
              combine_pdfs(
                printable_items.map do |item|
                  generator = CheckGenerator.new(item, company: render_company)
                  item.voided? ? generator.generate_voided : generator.generate
                end
              )
            end

          # The package is generated first so rendering never holds the
          # company lock. The PDF keeps check-number order.
          PayrollItem.record_batch_download!(@pay_period, printable_items, user: User.find(current_user_id), ip_address: request.remote_ip)

          pay_date_token = @pay_period.pay_date&.strftime("%Y-%m-%d") || "undated"
          filename = "checks_#{pay_date_token}_batch.pdf"
          send_data combined_pdf,
            type: "application/pdf",
            disposition: "attachment",
            filename: filename
        rescue LoadError
          render json: {
            error: "Batch PDF requires the combine_pdf gem. Please install it or contact your administrator."
          }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotFound
          render json: { error: "User not found" }, status: :unprocessable_entity
        rescue ArgumentError, PayrollSourceFreshness::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: "Failed to record audit events: #{e.record.errors.full_messages.join(', ')}" }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # POST /api/v1/admin/pay_periods/:pay_period_id/checks/mark_all_printed
        # Mark all unprinted checks in the period as printed.
        # -----------------------------------------------------------------------
        def mark_all_printed
          unless @pay_period.committed?
            return render json: { error: "Pay period is not committed" }, status: :unprocessable_entity
          end

          user = User.find(current_user_id)
          count = PayrollItem.mark_all_printed!(@pay_period, user: user, ip_address: request.remote_ip)

          render json: { marked_printed: count }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "User not found" }, status: :unprocessable_entity
        rescue ArgumentError, PayrollSourceFreshness::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: "Failed to record audit event: #{e.record.errors.full_messages.join(', ')}" }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # GET /api/v1/admin/pay_periods/:pay_period_id/checks/issue_review
        # What "Record issued" shows for each paycheck (number, amount, legal
        # payee, mailing address) and the instrument fingerprint the page
        # sends back to record it. Read-only.
        # Params: payroll_item_ids[] (at most CheckDeliveryBatch::MAX_CHECKS)
        # -----------------------------------------------------------------------
        def issue_review
          ids = Array(params.require(:payroll_item_ids)).map { |id| Integer(id.to_s, 10) }.uniq
          raise ArgumentError, "Review #{CheckDeliveryBatch::MAX_CHECKS} checks or fewer at a time" if ids.size > CheckDeliveryBatch::MAX_CHECKS

          items = @pay_period.payroll_items.where(id: ids).order(:id).to_a
          raise ArgumentError, "Some of these checks are not part of this pay period. Refresh and try again." unless items.size == ids.size

          review = CheckIssueReview.new(items)
          render json: { data: { checks: items.map { |item| review.row(item) } } }
        rescue ActionController::ParameterMissing, ArgumentError, TypeError => e
          render json: { error: e.message, details: { base: [ e.message ] } }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # POST /api/v1/admin/pay_periods/:pay_period_id/checks/mark_all_delivered
        # Records one handoff for several checks through CheckDeliveryBatch:
        # each check is recorded as the single action records it, with the
        # check number, net amount and fingerprint the person reviewed (from
        # issue_review). All or nothing.
        # Body: { checks: [{ payroll_item_id, check_number, net_pay, fingerprint }],
        #         delivered_on, delivery_method, attestation,
        #         year_change_confirmed, evidence_reference, note }
        # -----------------------------------------------------------------------
        def mark_all_delivered
          checks = batch_delivery_checks
          result = CheckDeliveryBatch.new(
            pay_period: @pay_period,
            user: User.find(current_user_id),
            checks: checks,
            delivered_on: params.require(:delivered_on),
            delivery_method: params.require(:delivery_method),
            attestation: params[:attestation],
            evidence_reference: params[:evidence_reference],
            note: params[:note],
            year_change_confirmed: params[:year_change_confirmed],
            ip_address: request.remote_ip,
            on_recorded: ->(item) { record_batch_delivery_audit!(item, batch_size: checks.size) }
          ).call
          skip_default_audit_log!

          refreshed = PayrollItem.includes(:time_tracking_entry_allocations, { check_events: :user }, employee: :department)
                                 .where(id: result.items.map(&:id)).order(:check_number, :id).to_a
          packaged_numbers = CheckExposureHistory.packaged_numbers(company_id: @pay_period.company_id, checks: refreshed)
          render json: {
            data: { payroll_items: refreshed.map { |item| check_item_json(item, packaged_numbers:) } },
            meta: { recorded_count: result.recorded.size, already_delivered_count: result.already_delivered_count }
          }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "User not found", details: { user: [ "not found" ] } }, status: :unprocessable_entity
        rescue ActionController::ParameterMissing, ArgumentError, PayrollSourceFreshness::Error => e
          render_delivery_error(e)
        rescue ActiveRecord::RecordInvalid => e
          message = "Failed to record audit event: #{e.record.errors.full_messages.join(', ')}"
          render json: { error: message, details: e.record.errors.messages }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # GET /api/v1/admin/payroll_items/:payroll_item_id/check
        # Download a single check PDF.
        # -----------------------------------------------------------------------
        def show
          require_payment_released!
          unless @payroll_item.pay_period.committed?
            return render json: { error: "Check PDF is only available for committed pay periods" }, status: :unprocessable_entity
          end

          if @payroll_item.check_number.blank?
            return render json: { error: "No check number assigned to this payroll item" }, status: :unprocessable_entity
          end

          render_company = render_company_for(@payroll_item.pay_period.company)
          pdf_data = filename = nil
          # p5.04: a detached AIRE check renders only under lock, after it matches the live, unretired check.
          Timekeeping::Retirement::DetachedInstrumentRetirementPolicy.with_verified_pdf(@payroll_item) do
            if render_company.first_hawaiian_4up_checks?
              generator = FirstHawaiianFourUpCheckGenerator.new(
                company: render_company,
                payroll_items: [ @payroll_item ],
                starting_slot: params[:starting_slot]
              )
              pdf_data = generator.generate
              filename = "fhb_check_#{@payroll_item.check_number || 'UNASSIGNED'}_#{@payroll_item.employee_id}.pdf"
            else
              generator = CheckGenerator.new(@payroll_item, company: render_company)
              pdf_data  = @payroll_item.voided? ? generator.generate_voided : generator.generate
              filename = generator.filename
            end
          end

          # Time recorded while the PDF was drawn can put the payroll on hold.
          require_payment_released!
          send_data pdf_data,
            type: "application/pdf",
            disposition: "attachment",
            filename: filename
        rescue ArgumentError => e
          render json: { error: e.message }.merge(payment_hold_named(e)), status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # POST /api/v1/admin/payroll_items/:payroll_item_id/check/release_number
        # -----------------------------------------------------------------------
        def release_check_number
          require_direct_recent_verification!(impersonation_error: "Exit Sign in as before releasing a check number.")
          return if performed?

          release = CheckNumberRelease.release_existing!(@payroll_item, params.permit(:token, :confirmation).to_h) do
            revalidate_current_company_write_access!(company: @payroll_item.company, capability: :break_glass)
          end
          skip_default_audit_log!
          render json: { release: check_event_json(release) }
        rescue CheckNumberRelease::Error, ActiveRecord::RecordInvalid => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/payroll_items/:payroll_item_id/check/mark_printed
        def mark_printed
          unless @payroll_item.pay_period.committed?
            return render json: { error: "Check actions are only available for committed pay periods" }, status: :unprocessable_entity
          end

          user = User.find(current_user_id)
          result = @payroll_item.mark_printed!(user: user, ip_address: request.remote_ip)

          render json: {
            payroll_item: check_item_json(@payroll_item.reload),
            already_printed: result[:already_printed]
          }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "User not found" }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: "Failed to record audit event: #{e.record.errors.full_messages.join(', ')}" }, status: :unprocessable_entity
        end

        # Printing prepares a paper check; delivery is the explicit payment event.
        def mark_delivered
          unless @payroll_item.pay_period.committed?
            message = "Check actions are only available for committed pay periods"
            return render json: { error: message, details: { base: [ message ] } }, status: :unprocessable_entity
          end

          user = User.find(current_user_id)
          result = @payroll_item.mark_delivered!(
            user: user,
            delivered_on: params.require(:delivered_on),
            delivery_method: params.require(:delivery_method),
            attestation: params[:attestation],
            evidence_reference: params[:evidence_reference],
            note: params[:note],
            ip_address: request.remote_ip,
            # All required (fingerprint from issue_review): a missing one is
            # refused, so an old screen can't issue a replacement check.
            expected_check_number: params[:expected_check_number],
            expected_net_pay: params[:expected_net_pay],
            expected_fingerprint: params[:expected_fingerprint],
            year_change_confirmed: params[:year_change_confirmed]
          )

          render json: {
            data: { payroll_item: check_item_json(@payroll_item.reload) },
            meta: { already_delivered: result[:already_delivered] }
          }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "User not found", details: { user: [ "not found" ] } }, status: :unprocessable_entity
        rescue ActionController::ParameterMissing, ArgumentError => e
          render_delivery_error(e)
        rescue ActiveRecord::RecordInvalid => e
          message = "Failed to record audit event: #{e.record.errors.full_messages.join(', ')}"
          render json: { error: message, details: e.record.errors.messages }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # POST /api/v1/admin/payroll_items/:payroll_item_id/void
        # Void a check with a written reason.
        # Body: { reason: "..." }
        # -----------------------------------------------------------------------
        # Records externally completed bank payment. This does not initiate ACH.
        def confirm_direct_deposit_payment
          user = User.find(current_user_id)
          confirmation = nil
          already_confirmed = false
          PayrollItem.transaction do
            CheckWriteLock.lock!(company_id: @payroll_item.company_id, pay_period_ids: [ @payroll_item.pay_period_id ])
            @payroll_item.with_source_release_fence do
              @payroll_item.lock!
              confirmation = @payroll_item.direct_deposit_payment_confirmation
              if confirmation
                already_confirmed = true
              else
                confirmation = @payroll_item.create_direct_deposit_payment_confirmation!(
                  user: user,
                  settled_on: Date.iso8601(params.require(:settled_on).to_s),
                  bank_reference: params.require(:bank_reference).to_s.strip,
                  note: params[:note].to_s.strip.presence,
                  ip_address: request.remote_ip
                ) if ActiveModel::Type::Boolean.new.cast(params[:attestation])
                raise ArgumentError, "Confirm that the bank transfer was completed" unless confirmation
              end
            end
          end
          render json: {
            payment_confirmation: {
              settled_on: confirmation.settled_on.iso8601,
              bank_reference: confirmation.bank_reference,
              confirmed_at: confirmation.created_at.iso8601
            },
            already_confirmed: already_confirmed
          }
        rescue ActiveRecord::RecordNotFound, ActionController::ParameterMissing, Date::Error, ArgumentError, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def void
          unless @payroll_item.pay_period.committed?
            return render json: { error: "Check actions are only available for committed pay periods" }, status: :unprocessable_entity
          end

          reason = params[:reason].to_s.strip
          user   = User.find(current_user_id)

          @payroll_item.void!(user: user, reason: reason, ip_address: request.remote_ip,
            expected_check_number: CheckActionReview.expected_number(params))

          render json: { payroll_item: check_item_json(@payroll_item.reload) }
        rescue ActiveRecord::RecordNotFound
          render json: { error: "User not found" }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: "Failed to record audit event: #{e.record.errors.full_messages.join(', ')}" }, status: :unprocessable_entity
        end

        def reverse_paycheck
          ReversePaycheckService.call(payroll_item: @payroll_item, actor: User.find(current_user_id), reason: params[:reason],
            expected_check_number: CheckActionReview.expected_number(params))
          render json: { payroll_item: check_item_json(@payroll_item.reload) }
        rescue ArgumentError, ActiveRecord::RecordInvalid, PayrollLiabilityPostingService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # POST /api/v1/admin/payroll_items/:payroll_item_id/reprint
        #
        # Reprint flow (in-place reassignment — no duplicate payroll items):
        #   1. Audit-log the old check number as voided (check_event: "voided")
        #   2. Reserve a new check number from the company sequence
        #   3. Reassign the payroll item's check_number to the new value
        #   4. Clear the printed-at timestamp so it's ready for printing
        #   5. Store reprint_of_check_number for traceability
        #   6. Audit-log the reprint event
        #
        # The payroll item itself (gross/net pay etc.) is NEVER changed.
        # The voided=true flag is NOT set — the payroll obligation is still valid.
        # -----------------------------------------------------------------------
        def reprint
          unless @payroll_item.pay_period.committed?
            return render json: { error: "Check actions are only available for committed pay periods" }, status: :unprocessable_entity
          end

          reason = CheckActionReview.reason(params)
          if reason.blank?
            return render json: { error: "A reason is required to reissue a check" }, status: :unprocessable_entity
          end

          requested_check_number = params[:replacement_check_number].to_s.strip.presence

          user    = User.find(current_user_id)
          period  = @payroll_item.pay_period
          company = period.company

          original_check_number = nil
          new_check_number = nil

          ActiveRecord::Base.transaction do
            # The check write lock before reserving a new number. The
            # native-time release fence verifies once (p2.10).
            CheckWriteLock.lock!(company_id: company.id, pay_period_ids: [ period.id ])
            company.reload
            period.reload
            @payroll_item.with_source_release_fence do
              @payroll_item.lock!
              CheckActionReview.verify!(@payroll_item, CheckActionReview.expected_number(params))
              # p5.04: a detached AIRE check is reissued only with bank non-clearing proof.
              Timekeeping::Retirement::DetachedInstrumentRetirementPolicy.refuse!(@payroll_item, :reprint)
              raise ArgumentError, "Check actions are only available for committed pay periods" unless period.committed?
              raise ArgumentError, "Cannot reissue: paycheck has been reversed" unless @payroll_item.payroll_included?
              raise ArgumentError, "Review the linked source accounting correction before reissuing" if @payroll_item.source_accounting_correction_linked?
              raise ArgumentError, "Review the duplicate check reconciliation before reissuing" if @payroll_item.duplicate_check_linked?
              if (blocker = TimeTracking::PaymentCancellationBridge.blocker_for(@payroll_item))
                raise ArgumentError, blocker
              end
              if CheckReconciliationStatus.for(@payroll_item) == "cleared"
                raise ArgumentError, "Reverse the clearing evidence before reissuing this check"
              end
              raise ArgumentError, "Cannot reissue: no check number assigned" if @payroll_item.check_number.blank?

              original_check_number = @payroll_item.check_number

              cancel_payment = PayrollPaymentMethodEligibility.new(@payroll_item).check_has_activity?
              # Step 1: Void the old physical check (audit trail only — item itself stays active)
              @payroll_item.check_events.create!(
                user: user,
                event_type: "voided",
                check_number: original_check_number,
                reason: reason,
                evidence_reference: reason.first(200),
                details: { payroll_obligation_retained: true, payment_delivery_change: cancel_payment, original_check_cancelled: cancel_payment },
                ip_address: request.remote_ip
              ) unless @payroll_item.voided?

              # Step 2: Reserve or validate the replacement check number
              new_check_number = requested_check_number.present? ? reserve_requested_reissue_check_number!(company, requested_check_number, original_check_number) : company.next_check_number!

              # Step 3 & 4 & 5: Reassign in-place
              @payroll_item.update!(
                reprint_of_check_number: original_check_number,
                check_number:    new_check_number,
                check_printed_at: nil,
                check_print_count: 0,
                voided: false, voided_at: nil, voided_by_user_id: nil, void_reason: nil,
                check_prepared_at: nil, check_prepared_source_updated_at: nil
              )

              # Step 6: Log the reprint event
              @payroll_item.check_events.create!(
                user: user,
                event_type: "reprinted",
                check_number: new_check_number,
                reason: "Reissued replacement for voided check ##{original_check_number}: #{reason}",
                ip_address: request.remote_ip
              )
            end
          end

          render json: {
            original_check_number: original_check_number,
            replacement_check_number: new_check_number,
            reprint: check_item_json(@payroll_item.reload)
          }, status: :created
        rescue ActiveRecord::RecordNotFound
          render json: { error: "User not found" }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: "Failed to record audit event: #{e.record.errors.full_messages.join(', ')}" }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # PATCH /api/v1/admin/payroll_items/:payroll_item_id/check_number
        # Correct an assigned check number without changing payroll dollars.
        # -----------------------------------------------------------------------
        def update_check_number
          unless current_user
            return render json: { error: "User not found" }, status: :unprocessable_entity
          end

          updated_item = CheckNumberCorrectionService.new(
            payroll_item: @payroll_item,
            new_check_number: params[:check_number],
            reason: params[:reason],
            actor: current_user,
            ip_address: request.remote_ip,
            **NextCheckNumberAdvance.confirmation_from(params)
          ).call

          render json: { payroll_item: check_item_json(updated_item) }
        rescue NextCheckNumberAdvance::Conflict => e
          render json: e.payload, status: :conflict
        rescue CheckNumberCorrectionService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # POST /api/v1/admin/payroll_items/:payroll_item_id/replace_check_preview
        #
        # Read-only delta preview for the Replace (uncashed) modal. Returns the
        # original snapshot, the recomputed corrected snapshot, the mode
        # (:in_place vs :void_and_reissue based on whether the original was
        # printed), and a meta block driving the UI's submit-button state.
        # -----------------------------------------------------------------------
        def replace_preview
          unless @payroll_item.pay_period.committed?
            return render json: { error: "Replace flow is only available for committed pay periods" }, status: :unprocessable_entity
          end

          preview = ReplaceCheckService.preview(
            payroll_item:    @payroll_item,
            corrected_inputs: permit_replace_check_inputs
          )
          render json: preview
        rescue ReplaceCheckService::ReplaceError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # POST /api/v1/admin/payroll_items/:payroll_item_id/replace_check
        #
        # Atomically:
        #   1. Subtract the original item's contribution from employee + company YTD.
        #   2. (printed-only) Audit-log the void of the original check #.
        #   3. Apply the corrected inputs to the item and re-run PayrollCalculator
        #      with YTD context that excludes this item (so taxes match a
        #      from-scratch run with the new inputs).
        #   4. (printed-only) Assign a fresh check #; set replaced_check_number
        #      to the original. (unprinted: keep same check #.)
        #   5. Re-add to YTD with the new (corrected) values.
        #   6. Audit-log a `replaced` event with a structured before/after summary.
        #
        # Body: { corrected_inputs: {...}, reason: "..." }
        # -----------------------------------------------------------------------
        def replace_check
          unless @payroll_item.pay_period.committed?
            return render json: { error: "Replace flow is only available for committed pay periods" }, status: :unprocessable_entity
          end

          # `current_user` on ApplicationController already memoizes the
          # User object — calling `User.find(current_user_id)` would
          # re-issue a SELECT for the same row we already loaded for
          # auth. Use `current_user` directly.
          unless current_user
            return render json: { error: "User not found" }, status: :unprocessable_entity
          end

          updated_item = ReplaceCheckService.replace!(
            payroll_item:    @payroll_item,
            corrected_inputs: permit_replace_check_inputs,
            reason:          params[:reason].to_s.strip,
            actor:           current_user,
            ip_address:      request.remote_ip,
            expected_check_number: CheckActionReview.expected_number(params),
            high_hours_confirmation: high_hours_confirmation(@payroll_item.employee_id)
          )

          render json: { payroll_item: check_item_json(updated_item) }, status: :ok
        rescue ReplaceCheckService::InvalidStateError,
               ReplaceCheckService::UnsupportedEmployeeError,
               ReplaceCheckService::MissingHistoricalContextError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ReplaceCheckService::InvalidInputError, ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # GET /api/v1/admin/companies/:company_id/check_settings
        # -----------------------------------------------------------------------
        def check_settings
          render json: { check_settings: company_check_settings_json(@company) }
        end

        # -----------------------------------------------------------------------
        # PATCH /api/v1/admin/companies/:company_id/check_settings
        # -----------------------------------------------------------------------
        def update_check_settings
          permitted = check_settings_update_params

          [ :check_offset_x, :check_offset_y ].each do |key|
            next unless permitted.key?(key)
            value = permitted[key]
            if value.blank?
              permitted[key] = 0
              next
            end
            next if value.is_a?(Numeric)
            next if value.to_s.match?(/\A-?\d+(\.\d+)?\z/)

            return render json: { errors: [ "#{key} must be a number" ] }, status: :unprocessable_entity
          end

          target_stock_type = permitted[:check_stock_type].presence || @company.check_stock_type
          normalize_and_sanitize_layout_config!(permitted, current_stock_type: target_stock_type)

          calibration_attributes = permitted.slice(:check_offset_x, :check_offset_y, :check_layout_config)
          expected_profile_version = permitted[:printer_profile_lock_version]
          company_attributes = permitted.except(
            :check_offset_x, :check_offset_y, :check_layout_config, :printer_profile_lock_version
          )
          selected_profile = selected_profile_for(@company.organization_id, target_stock_type)

          Company.transaction do
            @company.lock!
            revalidate_current_company_write_access!(company: @company, capability: :manage_client_check_settings)
            if calibration_attributes.present? && selected_profile.present?
              if expected_profile_version.blank?
                raise ArgumentError, "Reload the selected printer profile before saving calibration"
              end
              if selected_profile.lock_version != expected_profile_version.to_i
                raise ActiveRecord::StaleObjectError.new(selected_profile, "update")
              end
              selected_profile.update!(calibration_attributes.merge(updated_by: current_user))
            elsif calibration_attributes.present?
              # Preserve the pre-profile behavior during the additive rollout.
              # Once a user selects a profile, calibration is saved only there.
              company_attributes.merge!(calibration_attributes, active_printer_profile_id: nil)
            end
            @company.update!(company_attributes) if company_attributes.present?
          end

          render json: { check_settings: company_check_settings_json(@company.reload) }
        rescue ArgumentError => e
          render json: { errors: [ e.message ] }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ActiveRecord::StaleObjectError
          render json: {
            error: "The selected printer profile changed while you were editing it. Reload and try again."
          }, status: :conflict
        end

        # -----------------------------------------------------------------------
        # GET /api/v1/admin/companies/:company_id/check_layout
        # Returns the generator-resolved layout so the UI can edit the same
        # field coordinates used by the PDF renderer.
        # -----------------------------------------------------------------------
        def check_layout
          render json: { check_layout: company_check_layout_json(layout_preview_company(@company)) }
        end

        # -----------------------------------------------------------------------
        # POST /api/v1/admin/companies/test_check_pdf
        # Renders a sample check using draft settings from the Check Settings UI.
        # Nothing is persisted and no real check/payroll records are created.
        # -----------------------------------------------------------------------
        def test_check_pdf
          preview_company = check_settings_preview_company(@company)
          sample_type = params[:sample_type].presence || "payroll"

          pdf_data = case sample_type
          when "payroll"
            sample_item = build_test_payroll_item(preview_company)
            if preview_company.first_hawaiian_4up_checks?
              FirstHawaiianFourUpCheckGenerator.new(company: preview_company, payroll_items: [ sample_item ]).generate
            else
              CheckGenerator.new(sample_item, company: preview_company).generate
            end
          when "fit", "grt", "vendor"
            sample_check = build_test_non_employee_check(preview_company, sample_type)
            if preview_company.first_hawaiian_4up_checks?
              FirstHawaiianFourUpCheckGenerator.new(company: preview_company, non_employee_checks: [ sample_check ]).generate
            else
              NonEmployeeCheckGenerator.new(sample_check, company: preview_company).generate
            end
          else
            return render json: { error: "Unknown test check type" }, status: :unprocessable_entity
          end

          send_data pdf_data,
            type: "application/pdf",
            disposition: "inline",
            filename: "test_check_#{sample_type}_#{PayrollBusinessClock.today}.pdf"
        rescue StandardError => e
          Rails.logger.error("[ChecksController#test_check_pdf] #{e.class}: #{e.message}")
          render json: { error: "Failed to generate test check" }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # PATCH /api/v1/admin/companies/:company_id/next_check_number
        # Sets the next blank check number, forward or back down, as long as it
        # stays above every issued, used or retired check number.
        # -----------------------------------------------------------------------
        def update_next_check_number
          result = ApplicationRecord.transaction do
            # The check write lock (organization, then company), then access,
            # judged on the company as it is now that it is locked.
            CheckWriteLock.lock!(company_id: @company.id)
            @company.reload
            revalidate_current_company_write_access!(company: @company, capability: :manage_client_check_settings)
            UpdateCompanyNextCheckNumberService.new(
              company: @company,
              next_check_number: params[:next_check_number],
              expected_next_check_number: params.key?(:expected_next_check_number) ? params[:expected_next_check_number] : UpdateCompanyNextCheckNumberService::UNSET,
              actor: current_user,
              ip_address: request.remote_ip,
              user_agent: request.user_agent,
              request_id: request.request_id
            ).call
          end

          skip_default_audit_log!
          render json: {
            check_settings: company_check_settings_json(@company),
            next_check_number_before: result.fetch(:before),
            next_check_number_after: result.fetch(:after)
          }
        rescue UpdateCompanyNextCheckNumberService::Changed => e
          render json: e.payload, status: :conflict
        rescue UpdateCompanyNextCheckNumberService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        end

        # -----------------------------------------------------------------------
        # GET /api/v1/admin/companies/:company_id/alignment_test_pdf
        # -----------------------------------------------------------------------
        def alignment_test_pdf
          preview_company = if request.post? && params[:check_settings].present?
            check_settings_preview_company(@company)
          else
            render_company_for(@company)
          end
          pdf_data =
            if preview_company.first_hawaiian_4up_checks?
              FirstHawaiianFourUpCheckGenerator.new(company: preview_company).alignment_test
            else
              # Build a dummy payroll item for the alignment generator
              stub_item = build_alignment_stub_item(preview_company)
              CheckGenerator.new(stub_item, company: preview_company).alignment_test
            end

          # Log the alignment test event (uses system user — company-level action)
          # We log to audit_logs rather than check_events since there's no real payroll item
          AuditLog.record!(
            user: User.find(current_user_id),
            company_id: @company.id,
            action: "alignment_test_generated",
            record_type: "Company",
            record_id: @company.id,
            metadata: {
              company_name: @company.name,
              printer_profile_id: selected_profile_for(@company.organization_id, preview_company.check_stock_type)&.id
            }.compact,
            ip_address: request.remote_ip,
            user_agent: request.user_agent
          )

          send_data pdf_data,
            type: "application/pdf",
            disposition: "attachment",
            filename: "alignment_test_#{@company.name.parameterize}_#{PayrollBusinessClock.today}.pdf"
        rescue StandardError => e
          render json: { error: "Failed to generate alignment test: #{e.message}" }, status: :unprocessable_entity
        end

        private

        # Refuses this paycheck's PDF while its payroll is on hold. A voided
        # check pays nobody. Uncached, so a second call reads the time again.
        def require_payment_released!
          return if @payroll_item.voided?

          ActiveRecord::Base.uncached do
            PayrollItem.transaction { @payroll_item.with_source_release_fence { @payroll_item.ensure_financial_source_payment_ready! } }
          end
        end

        def reserve_requested_reissue_check_number!(company, requested_check_number, original_check_number)
          normalized = requested_check_number.to_s.strip
          raise ArgumentError, "Replacement check number must be numeric" unless normalized.match?(/\A\d+\z/)
          raise ArgumentError, "Replacement check number must be greater than 0" if normalized.to_i < 1
          raise ArgumentError, "Replacement check number cannot exceed 9,999,999" if normalized.to_i > 9_999_999
          if CheckNumberIdentity.same?(normalized, original_check_number)
            raise ArgumentError, "Replacement check number must be different from the original check number"
          end

          company.lock!
          # By number identity (CheckNumberIdentity): a padded copy is the same number.
          case company.check_number_conflicts([ normalized ], excluding_payroll_item_ids: [ @payroll_item.id ])[normalized]
          when :retired then raise ArgumentError, Company.retired_check_number_message(normalized)
          when :payroll, :standalone then raise ArgumentError, "Check number #{normalized} is already in use for this company"
          end

          next_number = normalized.to_i + 1
          company.update!(next_check_number: next_number) if next_number > company.next_check_number.to_i
          normalized
        end

        # -----------------------------------------------------------------------
        # Strong-params extraction for the replace-check endpoints'
        # `corrected_inputs` payload.
        #
        # The service layer already does
        # `(corrected_inputs || {}).symbolize_keys.slice(*REPLACEABLE_INPUT_FIELDS)`
        # — so `to_unsafe_h` here was *safe*, but it bypassed the
        # strong-params discipline the rest of the API follows. This
        # helper expresses the contract at the controller boundary:
        # scalar replaceable fields are explicitly permitted, and the
        # array fields (`custom_earnings`, `wage_rate_hours`) are
        # permitted with their known nested shapes. Anything else is
        # dropped. The `wage_rate_hours` shape mirrors the one used by
        # PayrollItemsController#payroll_item_params for consistency.
        # -----------------------------------------------------------------------
        def permit_replace_check_inputs
          raw = params[:corrected_inputs]
          return {} if raw.blank?

          raw = ActionController::Parameters.new(raw) unless raw.is_a?(ActionController::Parameters)

          scalar_fields = ReplaceCheckService::REPLACEABLE_INPUT_FIELDS - %i[custom_earnings custom_deductions wage_rate_hours]

          raw.permit(
            *scalar_fields,
            custom_earnings: [ :label, :amount ],
            custom_deductions: [ :label, :amount ],
            wage_rate_hours: [
              :employee_wage_rate_id, :label, :rate, :regular_hours,
              :overtime_hours, :holiday_hours, :pto_hours, :is_primary, :active
            ]
          ).to_h
        end

        DELIVERY_ERROR_CODES = {
          PayrollItem::ReviewedCheckChanged => "check_changed",
          PayrollItem::IssueYearConfirmationRequired => "issue_year_confirmation_required"
        }.freeze

        def render_delivery_error(error)
          code = DELIVERY_ERROR_CODES.find { |klass, _| error.is_a?(klass) }&.last
          render json: { error: error.message, details: { base: [ error.message ] }, code: code }.compact, status: :unprocessable_entity
        end

        def batch_delivery_checks
          Array(params.require(:checks)).map do |row|
            row.respond_to?(:permit) ? row.permit(:payroll_item_id, :check_number, :net_pay, :fingerprint).to_h : row
          end
        end

        # The same activity entry the single-check action writes, one per check.
        def record_batch_delivery_audit!(item, batch_size:)
          AuditLog.record!(
            actor: current_audit_actor,
            organization_id: Current.user&.organization_id,
            company_id: audit_company_id,
            action: "checks#mark_delivered",
            record_type: "checks",
            subject_name: item.employee&.full_name,
            metadata: {
              http_method: request.request_method,
              path: request.path,
              pay_period_id: @pay_period.id,
              payroll_item_id: item.id,
              employee_name: item.employee&.full_name,
              check_number: item.check_number,
              batch_size: batch_size
            }.compact,
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id,
            event_category: "activity"
          )
        end

        # -----------------------------------------------------------------------
        # Finders
        # -----------------------------------------------------------------------

        def set_pay_period
          @pay_period = PayPeriod.find(params[:pay_period_id])
          unless @pay_period.company_id == current_company_id
            render json: { error: "Pay period not found" }, status: :not_found and return
          end
        end

        def audit_pay_period_id
          @pay_period&.id || @payroll_item&.pay_period_id
        end

        def audit_record_metadata(_record)
          return {} unless @payroll_item

          { payroll_item_id: @payroll_item.id, employee_name: @payroll_item.employee&.full_name,
            check_number: (@payroll_item.check_number if document_response?) }.compact
        end

        def set_payroll_item
          @payroll_item = PayrollItem.includes(:payroll_item_earnings, :payroll_item_field_entries, { payroll_item_deductions: :deduction_type, check_events: :user, employee: :department, pay_period: :company }).find(params[:payroll_item_id])
          unless @payroll_item.pay_period.company_id == current_company_id
            render json: { error: "Payroll item not found" }, status: :not_found and return
          end
        end

        def set_company
          if params[:company_id].present? && params[:company_id].to_s != current_company_id.to_s
            return render json: { error: "Company context does not match the requested client" }, status: :forbidden
          end
          @company = Company.find_by(id: current_company_id)
          render json: { error: "Company not found" }, status: :not_found and return unless @company
        end

        # -----------------------------------------------------------------------
        # JSON helpers
        # -----------------------------------------------------------------------

        # A connected time-tracking blocker, else the pay run's native-time
        # release hold (p2.10), so the list matches what release enforces.
        # [sentence, hold_code] from one decision: payment_blocker is read
        # once per paycheck, and the code is the native-time hold's (W-F 4),
        # nil when the sentence isn't from it. As CheckPrintQueueService.
        def source_payment_hold(item)
          @source_payment_holds ||= {}
          @source_payment_holds[item.id] ||= begin
            blocker = TimeTracking::FinancialCorrectionService.payment_blocker(item)
            if blocker || item.voided?
              [ blocker, nil ]
            else
              hold = source_freshness_hold(item.pay_period_id) { item.pay_period }
              [ hold&.fetch(:message), hold&.fetch(:code) ]
            end
          end
        end

        # The block loads the payroll, only the first time it's needed.
        def source_freshness_hold(pay_period_id)
          @source_freshness_holds ||= {}
          unless @source_freshness_holds.key?(pay_period_id)
            @source_freshness_holds[pay_period_id] = PayrollSourceFreshness.release_hold(yield)
          end
          @source_freshness_holds[pay_period_id]
        end

        # The list's own word on the hold, only with the rule on. A voided
        # check carries no hold, but reissuing it makes a new check, so the
        # page reads the payroll's hold here.
        def payment_hold_meta
          return {} unless PayrollSourceFreshness.rule_on?

          { hold_rule: "on", payment_hold_code: source_freshness_hold(@pay_period.id) { @pay_period }&.fetch(:code) }.compact
        end

        # With the rule on, a refusal that is the payroll's hold names it and
        # its payroll, as a tax check's does. Any other refusal is its sentence.
        def payment_hold_named(error)
          hold = error.cause
          return {} unless PayrollSourceFreshness.rule_on? && hold.is_a?(PayrollSourceFreshness::StaleError)

          { code: hold.code, pay_period_id: @payroll_item.pay_period_id }
        end

        def check_item_json(item, packaged_numbers: nil)
          packaged_numbers ||= CheckExposureHistory.packaged_numbers(company_id: item.company_id, checks: [ item ])
          {
            id: item.id,
            pay_period_id: item.pay_period_id,
            employee_id: item.employee_id,
            employee_name: item.employee&.full_name,
            department_id: item.employee&.department_id,
            department_name: item.employee&.department&.name,
            check_number: item.check_number,
            net_pay: item.net_pay,
            gross_pay: item.gross_pay,
            check_status: item.check_status,
            check_exposure_recorded: CheckExposureHistory.paycheck_recorded?(item, packaged_numbers:),
            source_payment_blocker: source_payment_hold(item).first,
            source_payment_hold_code: source_payment_hold(item).last,
            reconciliation_status: CheckReconciliationStatus.for(item),
            payment_cancellation_sync: PaymentCancellationSyncState.for(item),
            aire_linked: item.time_tracking_entry_allocations.any?,
            check_printed_at: item.check_printed_at,
            check_prepared_at: item.check_prepared_at,
            check_print_count: item.check_print_count,
            payroll_included: item.payroll_included?,
            payroll_reversed_at: item.payroll_reversed_at,
            voided: item.voided,
            voided_at: item.voided_at,
            void_reason: item.void_reason,
            reprint_of_check_number: item.reprint_of_check_number,
            replaced_check_number: item.replaced_check_number,
            events: item.check_events.to_a.sort_by(&:created_at).map { |e| check_event_json(e) }
          }
        end

        def check_event_json(event)
          {
            id: event.id,
            event_type: event.event_type,
            check_number: event.check_number,
            reason: event.reason,
            user_id: event.user_id,
            user_name: event.user&.name,
            ip_address: event.ip_address,
            effective_on: event.effective_on,
            evidence_type: event.evidence_type,
            evidence_reference: event.evidence_reference,
            details: event.details,
            created_at: event.created_at
          }
        end

        def company_check_settings_json(company)
          render_settings = CheckRenderSettings.resolve(company: company, actor: current_user)
          render_company = render_settings.apply_to(company)
          {
            next_check_number: company.next_check_number,
            # Where the next number came from: the highest number in use and
            # what uses it, and the last recorded change to the counter.
            next_check_number_source: CheckNumberSuggestion.source(company,
              include_audit_detail: StaffRolePolicy.allowed?(current_user, :view_audit_history)),
            check_stock_type: company.check_stock_type,
            check_offset_x: render_company.check_offset_x,
            check_offset_y: render_company.check_offset_y,
            bank_name: company.bank_name,
            bank_address: company.bank_address,
            check_memo_template: company.check_memo_template,
            auto_create_fit_check: company.auto_create_fit_check,
            check_layout_config: sanitize_check_layout_config(company.check_stock_type, render_company.check_layout_config || {}),
            active_printer_profile_id: render_settings.printer_profile&.id,
            active_printer_profile_name: render_settings.printer_profile&.name,
            active_printer_profile_lock_version: render_settings.printer_profile&.lock_version
          }
        end

        def check_settings_preview_company(company)
          permitted = preview_check_settings_params
          company.dup.tap do |preview|
            preview.id = company.id
            preview.check_stock_type = permitted[:check_stock_type] if permitted.key?(:check_stock_type)
            preview.check_offset_x = permitted[:check_offset_x] if permitted.key?(:check_offset_x)
            preview.check_offset_y = permitted[:check_offset_y] if permitted.key?(:check_offset_y)
            preview.bank_name = permitted[:bank_name] if permitted.key?(:bank_name)
            preview.bank_address = permitted[:bank_address] if permitted.key?(:bank_address)
            preview.check_memo_template = permitted[:check_memo_template] if permitted.key?(:check_memo_template)
            preview.check_layout_config = permitted[:check_layout_config] if permitted.key?(:check_layout_config)
          end
        end

        def check_settings_update_params
          source = check_settings_update_param_source
          source.slice(*CHECK_SETTINGS_PARAM_KEYS).permit(
            *CHECK_SETTINGS_SCALAR_PARAMS,
            check_layout_config: {}
          ).to_h.with_indifferent_access
        end

        def check_settings_update_param_source
          root_has_settings = CHECK_SETTINGS_PARAM_KEYS.any? { |key| params.key?(key) }
          raw = root_has_settings ? params : params[:check]
          raw = {} if raw.blank?
          raw = ActionController::Parameters.new(raw) unless raw.is_a?(ActionController::Parameters)
          raw
        end

        def preview_check_settings_params
          raw = params[:check_settings].presence || {}
          raw = ActionController::Parameters.new(raw) unless raw.is_a?(ActionController::Parameters)
          permitted = raw.permit(
            :check_stock_type,
            :check_offset_x,
            :check_offset_y,
            :bank_name,
            :bank_address,
            :check_memo_template,
            check_layout_config: {}
          )

          normalize_and_sanitize_layout_config!(permitted, current_stock_type: @company.check_stock_type)

          [ :check_offset_x, :check_offset_y ].each do |key|
            permitted[key] = 0 if permitted.key?(key) && permitted[key].blank?
          end

          permitted
        end

        def company_check_layout_json(company)
          layout_company = company.dup
          layout_company.id = company.id
          layout_company.check_layout_config = sanitize_check_layout_config(company.check_stock_type, company.check_layout_config || {})

          if layout_company.first_hawaiian_4up_checks?
            generator = FirstHawaiianFourUpCheckGenerator
            layout = generator.resolved_layout_for(layout_company)
            page = generator.page_layout_metadata(layout_company)
          else
            generator = CheckGenerator
            layout = generator.resolved_layout_for(layout_company)
            page = generator.page_layout_metadata(layout_company)
          end

          {
            check_stock_type: layout_company.check_stock_type,
            check_offset_x: layout_company.check_offset_x,
            check_offset_y: layout_company.check_offset_y,
            default_layout_config: generator.default_layout_config,
            resolved_layout_config: layout,
            page: page
          }
        end

        def layout_preview_company(company)
          requested_stock_type = params[:check_stock_type].presence
          preview = company.dup.tap do |copy|
            copy.id = company.id
            copy.check_stock_type = requested_stock_type if requested_stock_type && Company::CHECK_STOCK_TYPES.include?(requested_stock_type)
          end
          render_company_for(preview).tap do |resolved|
            resolved.check_layout_config = sanitize_check_layout_config(resolved.check_stock_type, resolved.check_layout_config || {})
          end
        end

        def selected_profile_for(organization_id, stock_type)
          selection = current_user.user_printer_profile_selections.find_by(
            organization_id: organization_id,
            check_stock_type: stock_type
          )
          return unless selection

          PrinterProfile.active.find_by(id: selection.printer_profile_id, organization_id: organization_id)
        end

        def current_preview_revision
          @pay_period.payroll_review_packages.current.order(revision: :desc).first
        end

        def render_company_for(company, require_profile: false)
          CheckRenderSettings.resolve(
            company: company,
            actor: current_user,
            require_profile: require_profile
          ).apply_to(company)
        end

        def normalize_and_sanitize_layout_config!(permitted, current_stock_type:)
          target_stock_type = permitted[:check_stock_type].presence || current_stock_type
          if permitted.key?(:check_layout_config)
            permitted[:check_layout_config] = sanitize_check_layout_config(target_stock_type, permitted[:check_layout_config])
          elsif permitted.key?(:check_stock_type) && target_stock_type.to_s != current_stock_type.to_s
            permitted[:check_layout_config] = {}
          end
        end

        def sanitize_check_layout_config(stock_type, raw_config)
          CheckLayoutConfigSanitizer.call(stock_type: stock_type, config: raw_config)
        end

        # -----------------------------------------------------------------------
        # PDF merging (concatenate raw PDF binaries using Prawn)
        # -----------------------------------------------------------------------

        def combine_pdfs(pdf_binaries)
          # Use pdf-reader to merge page by page if available;
          # otherwise fall back to concatenation via a Prawn document with imports.
          # Since we don't have pdf-reader, we use CombinePDF-style approach:
          # Rebuild a single Prawn doc with one page per check.
          # Simplest robust approach: just concatenate — each PDF is already one page.
          # Use ghostscript if available, otherwise return first-page workaround.
          #
          # Production note: install `combine_pdf` gem for proper merging.
          # For now we build a simple multi-page doc from generators directly.
          return pdf_binaries.first if pdf_binaries.size == 1

          # Re-generate using a fresh shared Prawn doc — not possible to merge binary PDFs
          # without an external library. Use combine_pdf if available; otherwise return
          # a single-blob response and note in header.
          require "combine_pdf"
          combined = CombinePDF.new
          pdf_binaries.each { |data| combined << CombinePDF.parse(data) }
          combined.to_pdf
        rescue LoadError
          raise
        rescue StandardError => e
          raise ArgumentError, "Failed to merge check PDFs: #{e.message}"
        end

        # -----------------------------------------------------------------------
        # Alignment test stub (fake PayrollItem-like object for CheckGenerator)
        # -----------------------------------------------------------------------

        def build_alignment_stub_item(company)
          # Build a real unsaved stub for the generator
          pay_period = company.pay_periods.order(created_at: :desc).first ||
            PayPeriod.new(
              company: company,
              start_date: PayrollBusinessClock.today.beginning_of_month,
              end_date: PayrollBusinessClock.today,
              pay_date: PayrollBusinessClock.today,
              status: "committed"
            )

          employee = company.employees.active.first ||
            Employee.new(first_name: "Jane", last_name: "Sample", employment_type: "hourly", pay_rate: 12)

          item = PayrollItem.new(
            pay_period: pay_period,
            employee: employee,
            employment_type: "hourly",
            pay_rate: 12.00,
            hours_worked: 80,
            gross_pay: 960.00,
            net_pay: 742.50,
            withholding_tax: 96.00,
            social_security_tax: 59.52,
            medicare_tax: 13.92,
            total_deductions: 169.44,
            check_number: "XXXX",
            check_print_count: 0,
            voided: false
          )
          item
        end

        def build_test_payroll_item(company)
          pay_period = PayPeriod.new(
            company: company,
            start_date: PayrollBusinessClock.today.beginning_of_month,
            end_date: PayrollBusinessClock.today.beginning_of_month + 13.days,
            pay_date: PayrollBusinessClock.today,
            status: "committed"
          )
          employee = Employee.new(
            company: company,
            first_name: "Jane",
            last_name: "Sample",
            employment_type: "hourly",
            pay_frequency: "biweekly",
            pay_rate: 15.55,
            address_line1: "123 Marine Dr",
            city: "Hagatna",
            state: "GU",
            zip: "96910"
          )

          PayrollItem.new(
            company: company,
            pay_period: pay_period,
            employee: employee,
            employment_type: "hourly",
            pay_rate: 15.55,
            hours_worked: 80,
            gross_pay: 1244.00,
            net_pay: 947.26,
            withholding_tax: 124.40,
            social_security_tax: 77.13,
            medicare_tax: 18.04,
            retirement_payment: 62.20,
            insurance_payment: 15.00,
            total_deductions: 296.74,
            check_number: "TEST",
            check_print_count: 0,
            voided: false
          )
        end

        def build_test_non_employee_check(company, sample_type)
          attrs = case sample_type
          when "fit"
            {
              payable_to: "Treasurer of Guam",
              amount: 1240.55,
              check_type: "tax_deposit",
              memo: "FIT deposit for payroll period",
              description: "Sample Federal Income Tax deposit",
              reference_number: "FIT-TEST",
              payment_period_type: "pay_period"
            }
          when "grt"
            {
              payable_to: "Treasurer of Guam",
              amount: 438.22,
              check_type: "grt",
              memo: "GRT payment for #{PayrollBusinessClock.today.strftime('%B %Y')}",
              description: "Sample Gross Receipts Tax payment",
              reference_number: "GRT-TEST",
              payment_period_type: "month",
              tax_year: PayrollBusinessClock.today.year,
              tax_month: PayrollBusinessClock.today.month
            }
          else
            {
              payable_to: "Sample Vendor LLC",
              amount: 325.00,
              check_type: "vendor",
              memo: "Sample vendor payment",
              description: "Sample vendor invoice payment",
              reference_number: "INV-TEST",
              payment_period_type: "none"
            }
          end

          NonEmployeeCheck.new(attrs.merge(
            company: company,
            check_number: "TEST",
            payment_date: PayrollBusinessClock.today,
            created_at: Time.current,
            updated_at: Time.current
          ))
        end
      end
    end
  end
end
