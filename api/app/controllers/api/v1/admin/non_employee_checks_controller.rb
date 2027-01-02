# frozen_string_literal: true

module Api
  module V1
    module Admin
      class NonEmployeeChecksController < BaseController
        # Fields that are user-editable AND that we audit changes to. We
        # intentionally exclude things like printed_at / voided_at / print_count
        # which are managed by their own lifecycle methods.
        AUDITED_FIELDS = %w[
          payable_to amount check_type memo description
          reference_number check_number payment_period_type
          tax_year tax_quarter tax_month due_date payment_date
          confirmation_number payment_method line_items
        ].freeze
        LIABILITY_LOCKED_FIELDS = %w[
          amount payable_to check_type payment_method pay_period_id
          payment_period_type tax_year tax_quarter tax_month
        ].freeze
        PAID_LOCKED_FIELDS = (
          LIABILITY_LOCKED_FIELDS + %w[payment_date confirmation_number check_number]
        ).freeze

        before_action :set_check, only: [ :show, :update, :destroy, :mark_printed, :mark_paid, :void_check, :check_pdf, :voucher_pdf, :history, :payroll_matches, :supersede_with_payroll_item ]

        before_action :require_supersession_access!, only: %i[supersede_with_payroll_item]

        LIST_INCLUDES = [
          :pay_period, :created_by, :paid_by, :current_catch_up, :line_items, :payroll_liability_check_allocations,
          :non_employee_check_supersession, { remittance_settlement_applications: :settlement }
        ].freeze

        # GET /api/v1/admin/non_employee_checks
        # Filters (check_type, status, q, from, to, active, ...) apply on the
        # server. With page (and per_page) it returns one page plus the count
        # and total of the whole filtered set; without page, every match, as
        # the pay-run panel and transmittals read it.
        def index
          query = NonEmployeeCheckListQuery.new(company_id: current_company_id, params:)
          # Don't include `:edits` here — the index payload only needs
          # the *count* of edits per check, not the rows themselves, and
          # eager-loading them would pull every audit JSONB row into
          # memory just to call `.size` on the array. Instead, fetch
          # only an `id → count` map in a single grouped query, then pass
          # those counts into `check_payload` via `edit_count:`.
          checks = query.page_scope.includes(*LIST_INCLUDES).to_a

          edit_counts = NonEmployeeCheckEdit
            .where(non_employee_check_id: checks.map(&:id))
            .group(:non_employee_check_id)
            .count

          proof_candidates = checks.select { |check| check.payment_method == "check" && !check.voided? && check.paid_at.nil? }.map(&:id)
          proofs = RemittanceSettlement.current.unapplied.where(company_id: current_company_id).naming_payments(proof_candidates)
            .pluck(:instrument_check_id, :issued_reservation_id)
          instruments = proofs.map(&:first).to_set
          issued = proofs.map(&:last).compact.to_set - instruments
          destroyable = NonEmployeeCheck.where(company_id: current_company_id, id: issued.to_a)
            .where.not(id: CheckReconciliationEvent.where(company_id: current_company_id).where.not(non_employee_check_id: nil).select(:non_employee_check_id))
            .where("check_number IS NULL OR check_number NOT IN (?)",
              CheckEvent.deliveries.where(company_id: current_company_id).where.not(check_number: nil).select(:check_number))
            .pluck(:id).to_set
          details = NonEmployeeCheckDetails.new(company_id: current_company_id, checks:)

          payload = {
            non_employee_checks: checks.map { |c|
              check_payload(c, edit_count: edit_counts[c.id] || 0, confirm_destroyed_or_unsent: destroyable.include?(c.id), details:)
            }
          }
          if query.paginated?
            summary = query.summary
            payload[:summary] = summary
            payload[:pagination] = query.pagination(summary[:count])
          end
          render json: payload
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/non_employee_checks/export
        # The Payments list as CSV: every payment the same filters match,
        # newest first, never just the page on screen.
        def export
          query = NonEmployeeCheckListQuery.new(company_id: current_company_id, params: params.except(:page, :per_page))
          checks = query.scope.includes(*LIST_INCLUDES).to_a
          details = NonEmployeeCheckDetails.new(company_id: current_company_id, checks:)
          response.headers["Cache-Control"] = "no-store"
          send_data NonEmployeeCheckCsv.new(checks:, details:).generate,
            filename: "checks_payments_#{PayrollBusinessClock.today.iso8601}.csv",
            type: "text/csv; charset=utf-8",
            disposition: "attachment"
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/non_employee_checks/:id
        def show
          render json: { non_employee_check: check_payload(@check, details: NonEmployeeCheckDetails.new(company_id: current_company_id, checks: [ @check ])) }
        end

        # POST /api/v1/admin/non_employee_checks
        def create
          attrs = check_params.to_h
          liability_entry_ids = liability_entry_ids_param
          pay_period_id = attrs["pay_period_id"] || attrs[:pay_period_id]
          pay_period = resolve_pay_period(pay_period_id) if pay_period_id.present?
          return if pay_period_id.present? && pay_period.nil?

          check = NonEmployeeCheck.new(attrs.except("pay_period_id", :pay_period_id))
          check.company_id = current_company_id
          check.created_by = current_user
          if pay_period
            check.pay_period = pay_period
            check.payment_period_type = "pay_period"
          end

          created = false
          duplicates = []
          ActiveRecord::Base.transaction(requires_new: true) do
            # Read past the query cache under the lock.
            ActiveRecord::Base.uncached do
              CheckWriteLock.lock!(company_id: check.company_id, pay_period_ids: [ check.pay_period_id ])
              check.company.reload
              if check.pay_period_id && PayPeriod.find(check.pay_period_id).voided?
                raise ArgumentError, "Cannot create a payment for a voided payroll"
              end
              # A paper check saves with the number the person saw and kept, or
              # with none (a draft that can't be printed until a number is
              # confirmed). Nothing assigns a number they didn't see.
              check.check_number = nil if check.payment_method != "check"
              counter = plan_check_number!(check.company, check.check_number, excluding_non_employee_check_id: nil)
              duplicates = refuse_unanswered_duplicate!(check)
              counter&.confirm!
              created = check.save
              if created && liability_entry_ids.any?
                PayrollLiabilityCheckAllocationService.allocate!(
                  non_employee_check: check,
                  entry_ids: liability_entry_ids
                )
                check.reload
              end
              if created
                # These audits sit beside the payment's own creation record,
                # not in place of it.
                keeping_default_audit do
                  counter&.apply!(check)
                  record_duplicate_override!(check, duplicates) if duplicates.any?
                end
              end
              raise ActiveRecord::Rollback unless created
            end
          end

          if created
            render json: { non_employee_check: check_payload(check) }, status: :created
          else
            render json: { errors: check.errors.full_messages }, status: :unprocessable_entity
          end
        rescue CheckNumberConflict::Error => e
          render json: e.payload, status: :unprocessable_entity
        rescue NextCheckNumberAdvance::Conflict, CheckNumberSuggestion::Changed, NonEmployeeCheckDuplicateFinder::Found => e
          render json: e.payload, status: :conflict
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique
          render json: { error: "Check number is already in use for this company" }, status: :unprocessable_entity
        rescue PayrollLiabilityCheckAllocationService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/non_employee_checks/next_check_number
        # The number a new paper payment is offered before saving.
        def next_check_number
          company = Company.find(current_company_id)
          render json: {
            suggested_check_number: CheckNumberSuggestion.peek(company),
            next_check_number: company.next_check_number
          }
        end

        # PATCH /api/v1/admin/non_employee_checks/:id
        def update
          attrs = check_params.to_h
          if attrs.key?("pay_period_id") || attrs.key?(:pay_period_id)
            pay_period_id = attrs["pay_period_id"] || attrs[:pay_period_id]
            pay_period = resolve_pay_period(pay_period_id) if pay_period_id.present?
            return if pay_period_id.present? && pay_period.nil?

            attrs["pay_period_id"] = pay_period&.id
            attrs["payment_period_type"] = if pay_period
              "pay_period"
            else
              attrs["payment_period_type"].presence || "none"
            end
          end

          # Snapshot the audited fields before we touch the record so the audit
          # log can capture an accurate before/after diff.
          reason = params[:reason].presence
          # The edit is of the check as the form showed it: its saved number
          # and version (ReviewedCheckState). An edit of a check saved since,
          # a renumber included, is refused instead of reverting it.
          reviewed = ReviewedCheckState.single(params, id: @check.id)

          # Track success inside the transaction rather than `return`-ing out of
          # the block — non-local return inside ActiveRecord::Base.transaction
          # works but obscures the rollback semantics and trips up readers
          # (and static analysis). We do all the writes atomically and then
          # render based on the outcome once we're back at the controller scope.
          updated = false
          changed = []
          ActiveRecord::Base.transaction do
            # Everything below is read past the query cache: a read made
            # before the lock must not stand in for one made under it.
            ActiveRecord::Base.uncached do
              # The company first, then the payment's current and target pay
              # periods read under it, then the payment row.
              CheckWriteLock.lock!(company_id: @check.company_id)
              current_period_id = NonEmployeeCheck.where(id: @check.id).pick(:pay_period_id)
              target_period_id = attrs.key?("pay_period_id") ? attrs["pay_period_id"] : current_period_id
              CheckWriteLock.lock!(company_id: @check.company_id, pay_period_ids: [ current_period_id, target_period_id ])
              @check.company.reload
              @check.lock!
              ReviewedCheckState.verify_row!(@check, reviewed)
              raise ArgumentError, "This software check is superseded by a payroll check" if @check.non_employee_check_supersession
              raise ArgumentError, "Cannot update a voided check" if @check.voided?
              if @check.paid_at.present? && locked_field_change?(attrs, PAID_LOCKED_FIELDS)
                raise ArgumentError, "Void and recreate a paid payment to change its financial or payment details"
              end
              if @check.payroll_liability_check_allocations.exists? && locked_field_change?(attrs, LIABILITY_LOCKED_FIELDS)
                raise ArgumentError, "Void and recreate a liability payment to change its recipient, amount, method, or reporting period"
              end
              if target_period_id && PayPeriod.find(target_period_id).voided?
                raise ArgumentError, "Cannot attach or update a payment for a voided payroll"
              end
              refuse_number_on_electronic_payment!(@check, attrs)
              before_snapshot = audit_snapshot(@check)
              counter = nil
              if attrs.key?("check_number") && check_number_value(attrs).to_s.strip != @check.check_number.to_s.strip
                refuse_locked_check_number_change!(@check, check_number_value(attrs))
                counter = plan_check_number!(@check.company, check_number_value(attrs), excluding_non_employee_check_id: @check.id)
              elsif NextCheckNumberAdvance.confirmation_submitted?(**NextCheckNumberAdvance.confirmation_from(params))
                NextCheckNumberAdvance.new(company: @check.company, numbers: [], **NextCheckNumberAdvance.confirmation_from(params)).verify_current!
              end

              # An edit that makes this payment look like another active one
              # asks first, like a create; one that leaves the matched fields
              # alone doesn't.
              @check.assign_attributes(attrs)
              duplicates = []
              if (@check.changed & NonEmployeeCheckDuplicateFinder::MATCH_FIELDS).any?
                duplicates = refuse_unanswered_duplicate!(@check)
              end
              counter&.confirm!

              if @check.save
                @check.line_items.reload if attrs.key?("line_items_attributes")
                after_snapshot = audit_snapshot(@check)
                changed = changed_fields(before_snapshot, after_snapshot)

                if changed.any?
                  @check.edits.create!(
                    edited_by: current_user,
                    before: before_snapshot.slice(*changed),
                    after: after_snapshot.slice(*changed),
                    changed_fields: changed,
                    reason: reason
                  )
                end

                if changed.include?("check_number")
                  counter&.apply!(@check)
                  sync_transmittal_check_number!(@check)
                end

                record_non_employee_check_audit!(
                  check: @check,
                  before_snapshot: before_snapshot,
                  after_snapshot: after_snapshot,
                  changed: changed,
                  reason: reason
                ) if changed.any?
                record_duplicate_override!(@check, duplicates, action: "non_employee_checks#duplicate_saved") if duplicates.any?

                updated = true
              else
                raise ActiveRecord::Rollback
              end
            end
          end

          unless updated
            return render json: { errors: @check.errors.full_messages }, status: :unprocessable_entity
          end

          skip_default_audit_log!

          # Reset the edits association so the freshly-created edit (or no-op)
          # is reflected in `edit_count` without issuing a second COUNT query.
          @check.edits.reset
          render json: { non_employee_check: check_payload(@check) }
        rescue ReviewedCheckState::Changed => e
          render json: e.payload.merge(non_employee_check: check_payload(@check.reload)), status: :conflict
        rescue CheckNumberConflict::Error => e
          render json: e.payload, status: :unprocessable_entity
        rescue NextCheckNumberAdvance::Conflict, CheckNumberSuggestion::Changed, NonEmployeeCheckDuplicateFinder::Found => e
          render json: e.payload, status: :conflict
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordNotUnique
          render json: { error: "Check number is already in use for this company" }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/non_employee_checks/:id/history
        def history
          edits = @check.edits.includes(:edited_by)
          render json: {
            history: edits.map { |edit| edit_payload(edit) }
          }
        end

        def payroll_matches
          candidates = NonEmployeeCheckSupersessionService.new(check: @check, actor: current_user).candidates
          render json: { payroll_matches: candidates.map do |item|
            {
              payroll_item_id: item.id,
              employee_name: item.employee.full_name,
              pay_period_id: item.pay_period_id,
              pay_date: item.pay_period.pay_date,
              check_number: item.check_number,
              net_pay: item.net_pay
            }
          end }
        end

        def supersede_with_payroll_item
          ActiveRecord::Base.transaction do
            evidence = NonEmployeeCheckSupersessionService.new(check: @check, actor: current_user).supersede!(
              payroll_item_id: params.require(:payroll_item_id), reason: params.require(:reason),
              recipient_verified: params[:recipient_verified] == true
            )
            AuditLog.record!(
              user: current_user, organization_id: @check.company.organization_id, company_id: @check.company_id,
              action: "non_employee_checks#superseded", record_type: "non_employee_checks", record_id: @check.id,
              subject_name: @check.payable_to,
              metadata: { payroll_item_id: evidence.payroll_item_id, reason: evidence.reason,
                          recipient_verified: true,
                          check_number: @check.check_number, amount: @check.amount.to_s },
              ip_address: request.remote_ip, user_agent: request.user_agent,
              request_id: request.request_id, event_category: "activity"
            )
          end
          skip_default_audit_log!
          render json: { non_employee_check: check_payload(@check.reload) }
        rescue ActionController::ParameterMissing, NonEmployeeCheckSupersessionService::Error,
               ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::StatementInvalid => e
          raise unless e.cause.is_a?(PG::RaiseException)

          Rails.logger.warn("Standalone check supersession failed database evidence verification")
          render json: { error: "The payroll link failed database verification. Refresh the matches and try again." },
            status: :unprocessable_entity
        end

        # DELETE /api/v1/admin/non_employee_checks/:id
        def destroy
          NonEmployeeCheck.transaction do
            @check.lock_check_write!
            @check.lock!
            # Read under the lock, so a void that lands first is seen: the
            # voided row is what keeps its number (and 0-padded copies of
            # it) from being used again.
            if @check.voided?
              return render json: { error: VOIDED_DELETE_MESSAGE }, status: :unprocessable_entity
            end
            if RemittanceSettlement.where(company_id: @check.company_id).naming_payments(@check.id).exists?
              return render json: { error: "This check is linked to recorded remittance proof and must remain in payment history" },
                status: :unprocessable_entity
            end

            if CheckCatchUp.exists?(non_employee_check_id: @check.id)
              return render json: { error: "Keep this payment for its catch-up history" }, status: :unprocessable_entity
            end
            if @check.paid_at.present?
              return render json: { error: "Void a paid payment instead of deleting it" }, status: :unprocessable_entity
            end
            if @check.payroll_liability_check_allocations.exists?
              return render json: {
                error: "Void a prepared liability payment instead of deleting it so its history is preserved"
              }, status: :unprocessable_entity
            end
            if @check.prepared_at.present? || @check.printed?
              return render json: { error: "Cannot delete a prepared check; void it instead" }, status: :unprocessable_entity
            end

            @check.destroy!
          end
          render json: { message: "Non-employee check deleted" }
        end

        # POST /api/v1/admin/non_employee_checks/:id/mark_printed
        # Takes the check number and saved version the person reviewed
        # (expected_check_number, expected_version; see ReviewedCheckState).
        # A check renumbered, cleared or edited since is refused with 409, so
        # a number they never saw is never certified as printed.
        def mark_printed
          @check.mark_printed!(reviewed: ReviewedCheckState.single(params, id: @check.id), actor: current_user)
          # mark_printed! recorded who printed this check.
          skip_default_audit_log!
          render json: { non_employee_check: check_payload(@check.reload) }
        rescue ReviewedCheckState::Changed => e
          render json: e.payload.merge(non_employee_check: check_payload(@check.reload)), status: :conflict
        rescue NonEmployeeCheck::PayRunOnHold => e
          render_on_hold(e)
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/non_employee_checks/:id/mark_paid
        # Takes the check number and saved version the Confirm Paid dialog
        # showed (expected_check_number, expected_version): a check
        # renumbered or saved since is refused with 409 before anything is
        # recorded, so the paid record is of the number the person confirmed.
        def mark_paid
          reviewed = ReviewedCheckState.single(params, id: @check.id)
          changed = @check.mark_paid!(
            actor: current_user,
            payment_date: params.require(:payment_date),
            confirmation_number: params[:confirmation_number],
            reviewed: reviewed
          )
          AuditLog.record!(
            user: current_user,
            organization_id: @check.company.organization_id,
            company_id: @check.company_id,
            action: "non_employee_checks#paid",
            record_type: "non_employee_checks",
            record_id: @check.id,
            subject_name: @check.payable_to,
            metadata: {
              check_number: @check.check_number,
              amount: @check.amount.to_s,
              payment_method: @check.payment_method,
              payment_date: @check.payment_date,
              confirmation_number: @check.confirmation_number,
              liability_allocation_ids: @check.payroll_liability_check_allocations.pluck(:id)
            }.compact,
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id,
            event_category: "activity"
          ) if changed
          skip_default_audit_log!
          render json: { non_employee_check: check_payload(@check.reload) }
        rescue ReviewedCheckState::Changed => e
          render json: e.payload.merge(non_employee_check: check_payload(@check.reload)), status: :conflict
        rescue NonEmployeeCheck::PayRunOnHold => e
          render_on_hold(e)
        rescue ActionController::ParameterMissing, ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/non_employee_checks/:id/void_check
        def void_check
          reason = CheckActionReview.reason(params)
          replacement = nil
          NonEmployeeCheck.transaction do
            recorded = RemittanceSettlements::VoidPaymentRecord.call(payment: @check, actor: current_user,
              reason:, released_reason: params[:released_reason],
              confirmed_destroyed_or_unsent: params[:confirmed_destroyed_or_unsent] == true,
              expected_check_number: CheckActionReview.expected_number(params))
            if params[:purpose] == "lost_check" && @check.payroll_tax_payment? && !recorded
              replacement = ReplaceLiabilityCheck.call(original: @check, actor: current_user)
            end
            skip_default_audit_log! if recorded
          end
          payload = { non_employee_check: check_payload(@check.reload) }
          payload[:replacement_check] = check_payload(replacement) if replacement
          render json: payload
        rescue ArgumentError, ActiveRecord::RecordInvalid, PayrollLiabilityCheckAllocationService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/non_employee_checks/batch_pdf
        # Builds one PDF for multiple non-employee checks. On First Hawaiian
        # 4-up stock this packs checks into consecutive slots, starting at the
        # operator-selected slot, so pay-period tax/vendor checks do not waste a
        # full four-check sheet per payment.
        # reviewed: [{ id, check_number, version }] for every check in the
        # batch (ReviewedCheckState). A batch that differs from what was
        # reviewed is refused whole (409) before anything is rendered.
        def batch_pdf
          reviewed = ReviewedCheckState.list(params[:reviewed])
          checks = reviewed_batch!(reviewed, include_printed: true)
          return if performed?

          rendered = rendered_faces(checks)
          render_company = render_company_for(checks.first.company)
          pdf_data = if render_company.first_hawaiian_4up_checks?
            FirstHawaiianFourUpCheckGenerator.new(
              company: render_company,
              non_employee_checks: checks,
              starting_slot: params[:starting_slot]
            ).generate
          else
            combine_pdfs(checks.map { |check| NonEmployeeCheckGenerator.new(check, company: render_company).generate })
          end

          verify_live_checks!(rendered, reviewed:)
          @printed_checks = checks
          send_data pdf_data,
            type: "application/pdf",
            disposition: "attachment",
            filename: non_employee_batch_filename(checks)
        rescue ReviewedCheckState::Changed, ChangedWhilePreparing => e
          render json: e.payload, status: :conflict
        rescue PayRunOnHold => e
          render_on_hold(e)
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue LoadError
          render json: {
            error: "Batch PDF requires the combine_pdf gem. Please install it or contact your administrator."
          }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/non_employee_checks/mark_all_printed
        # reviewed: [{ id, check_number, version }] for every unprinted check
        # in the batch. One check that differs from what was reviewed (or a
        # check nobody reviewed) refuses the whole batch with 409; nothing is
        # marked.
        def mark_all_printed
          reviewed = ReviewedCheckState.list(params[:reviewed])
          marked_count = nil
          NonEmployeeCheck.transaction do
            checks = reviewed_batch!(reviewed, include_printed: false)
            raise ActiveRecord::Rollback if performed?

            marked_count = NonEmployeeCheck.mark_all_printed!(checks, reviewed: reviewed.index_by(&:id), actor: current_user)
          end
          return if performed?

          render json: { marked_printed: marked_count }
        rescue ReviewedCheckState::Changed => e
          render json: e.payload, status: :conflict
        rescue NonEmployeeCheck::PayRunOnHold => e
          render_on_hold(e)
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/non_employee_checks/:id/check_pdf
        # Takes the number and saved version the page showed
        # (expected_check_number, expected_version): the PDF is of that
        # check, or nothing is rendered (409).
        def check_pdf
          reviewed = ReviewedCheckState.single(params, id: @check.id)
          @check = reviewed_check!(reviewed)
          if @check.non_employee_check_supersession
            return render json: { error: "This software check is superseded by a payroll check" }, status: :unprocessable_entity
          end
          unless @check.payment_method == "check"
            return render json: { error: "Only check payments have a printable check" }, status: :unprocessable_entity
          end
          # A check without a number has no printable face: both stock
          # generators would render an ordinary, negotiable check. So the
          # PDF stays closed for every non-voided numberless check, paid or
          # not (a paid one isn't a draft, and gets its own message).
          # The one exception is a check recorded through the paper-check
          # catch-up: both generators stamp it HISTORICAL RECORD / NOT
          # NEGOTIABLE (HistoricalCheckWatermark), so it can't be cashed.
          if @check.check_number.blank? && !@check.voided? && !@check.caught_up?
            message = @check.paid_at.present? ? PAID_WITHOUT_NUMBER_MESSAGE : UNNUMBERED_DRAFT_MESSAGE
            return render json: { error: message }, status: :unprocessable_entity
          end
          rendered = rendered_faces([ @check ])
          render_company = render_company_for(@check.company)
          if render_company.first_hawaiian_4up_checks?
            generator = FirstHawaiianFourUpCheckGenerator.new(
              company: render_company,
              non_employee_checks: [ @check ],
              starting_slot: params[:starting_slot]
            )
            pdf_data = generator.generate
            filename = "fhb_ne_check_#{@check.check_number || @check.id}.pdf"
          else
            generator = NonEmployeeCheckGenerator.new(@check, company: render_company)
            pdf_data  = @check.voided? ? generator.generate_voided : generator.generate
            filename = generator.filename
          end

          verify_live_checks!(rendered, reviewed: [ reviewed ], catch_up_allowed: @check.caught_up?, release: !@check.caught_up?)
          send_data pdf_data,
            type: "application/pdf",
            disposition: "inline",
            filename: filename
        rescue ReviewedCheckState::Changed, ChangedWhilePreparing => e
          render json: e.payload, status: :conflict
        rescue PayRunOnHold => e
          render_on_hold(e)
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/non_employee_checks/:id/voucher_pdf
        # Takes the number and saved version the page showed, like
        # check_pdf: the voucher is of that payment, or nothing is
        # rendered (409).
        def voucher_pdf
          reviewed = ReviewedCheckState.single(params, id: @check.id)
          @check = reviewed_check!(reviewed)
          rendered = rendered_faces([ @check ])
          pdf_data = (generator = NonEmployeeCheckVoucherGenerator.new(@check)).generate
          verify_live_checks!(rendered, reviewed: [ reviewed ], catch_up_allowed: true, release: false)
          send_data pdf_data,
            type: "application/pdf",
            disposition: "inline",
            filename: generator.filename
        rescue ReviewedCheckState::Changed, ChangedWhilePreparing => e
          render json: e.payload, status: :conflict
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        # Which checks are in a PDF, and their pay run: ids, a count and the
        # payee it shows, never amounts. A file with several runs' checks says
        # which are whose.
        def audit_record_metadata(_record)
          return {} unless action_name.in?(%w[check_pdf voucher_pdf batch_pdf]) && document_response?

          checks = @printed_checks || [ @check ].compact
          by_run = checks.group_by(&:pay_period_id).transform_values { |rows| rows.map(&:id) }
          { pay_period_id: (by_run.keys.first if by_run.one?), non_employee_check_ids: checks.map(&:id),
            PrintHistory::CHECKS_BY_RUN => (by_run.except(nil) if by_run.many?),
            check_count: checks.size, check_number: (checks.first.check_number if checks.one?),
            payee: (@check.payable_to unless @printed_checks) }.compact
        end

        def require_supersession_access!
          require_capability!(:manage_client_configuration)
        end

        def render_company_for(company)
          CheckRenderSettings.resolve(
            company: company,
            actor: current_user
          ).apply_to(company)
        end

        # Rendering can outlive a concurrent writer: a catch-up, a renumber,
        # a cleared number, a void, a supersession or an edit to what the
        # check face shows. Before the PDF leaves, read every rendered check
        # again under the same lock as those writers, past the query cache
        # (whose copy of the rows, their line items and their supersession is
        # from before the render), and refuse (409) unless each one still is
        # what was reviewed and exactly what was drawn.
        #
        # release: a check's PDF is payment, so it also waits for the pay run's
        # time-record hold, as print packages and paychecks do. A voucher, a
        # voided check and a historical copy pay nobody.
        def verify_live_checks!(rendered, reviewed:, catch_up_allowed: false, release: true)
          NonEmployeeCheck.transaction do
            ActiveRecord::Base.uncached do
              CheckWriteLock.lock!(company_id: current_company_id, pay_period_ids: rendered.values.map(&:pay_period_id))
              require_pay_runs_released!(rendered) if release
              # A catch-up recorded while rendering is named as such first.
              if !catch_up_allowed && CheckCatchUp.current.exists?(company_id: current_company_id, non_employee_check_id: rendered.keys)
                raise ArgumentError, "A check became historical. Refresh the preview."
              end
              begin
                ReviewedCheckState.verify_batch!(reviewed, batch_ids: rendered.keys, company_id: current_company_id)
              rescue ReviewedCheckState::Changed => e
                # It matched before rendering, so it changed while rendering.
                raise ChangedWhilePreparing.new(e.changed)
              end
              live = NonEmployeeCheck.where(company_id: current_company_id, id: rendered.keys)
                .includes(:non_employee_check_supersession, :line_items, :pay_period).order(:id).lock.to_a
              changed = rendered.filter_map do |id, face|
                check = live.find { |row| row.id == id }
                next if check && RenderedFace.of(check) == face

                { id: id, shown_number: face.check_number.presence, current_number: check&.check_number.presence }
              end
              raise ChangedWhilePreparing.new(changed) if changed.any?
            end
          end
        end

        # After the check write lock and before any check row lock, the order
        # every release fence takes.
        def require_pay_runs_released!(rendered)
          period_ids = rendered.values.reject(&:voided).filter_map(&:pay_period_id).uniq
          PayPeriod.where(company_id: current_company_id, id: period_ids).order(:id).each do |period|
            PayrollSourceFreshness.fence_release!(period)
          rescue PayrollSourceFreshness::Error => e
            raise PayRunOnHold.new(e, period)
          end
        end

        # With the hold rule on, the refusal names the hold and its payroll,
        # so the page can say what is on hold in its own words and link there.
        # With it off, the answer is the sentence alone.
        def render_on_hold(hold)
          payload = { error: hold.message }
          payload.merge!(code: hold.code, pay_period_id: hold.pay_period_id) if PayrollSourceFreshness.rule_on? && hold.code
          render json: payload, status: :unprocessable_entity
        end

        # The check a member route acts on, read again under the check write
        # lock and past the query cache, once it is known to still be what
        # the person reviewed. Raises ReviewedCheckState::Changed otherwise.
        def reviewed_check!(reviewed)
          NonEmployeeCheck.transaction do
            ActiveRecord::Base.uncached do
              CheckWriteLock.lock!(company_id: current_company_id, pay_period_ids: [ @check.pay_period_id ])
              ReviewedCheckState.verify_batch!([ reviewed ], batch_ids: [ reviewed.id ], company_id: current_company_id)
              NonEmployeeCheck.includes(*MEMBER_INCLUDES).find_by!(id: reviewed.id, company_id: current_company_id)
            end
          end
        end

        # The checks a batch route acts on, read under the check write lock
        # and past the query cache, once the batch is known to be exactly the
        # reviewed checks, each unchanged. In print order.
        def reviewed_batch!(reviewed, include_printed:)
          NonEmployeeCheck.transaction do
            ActiveRecord::Base.uncached do
              CheckWriteLock.lock!(company_id: current_company_id)
              checks = printable_batch_checks(include_printed:, reviewed:)
              next [] if performed?

              CheckWriteLock.lock!(company_id: current_company_id, pay_period_ids: checks.map(&:pay_period_id))
              ReviewedCheckState.verify_batch!(reviewed, batch_ids: checks.map(&:id), company_id: current_company_id)
              checks
            end
          end
        end

        # What a rendered check depends on, read before rendering: its number
        # exactly as stored, its state, the saved fields its face and stub
        # show, and the date it prints (which a pay-date correction on its pay
        # run can move without saving the check). Its pay period is only
        # used to take the lock.
        RenderedFace = Struct.new(:pay_period_id, :check_number, :voided, :superseded, :payment_method,
          :payable_to, :amount, :memo, :updated_at, :line_items, :printed_date) do
          def self.of(check)
            new(check.pay_period_id, check.check_number.to_s, check.voided?, check.non_employee_check_supersession.present?,
              check.payment_method, check.payable_to, check.amount.to_d, check.memo.to_s, check.updated_at.to_f,
              check.line_items.map { |item| [ item.id, item.amount.to_d, item.description.to_s ] },
              check.effective_payment_date)
          end
        end

        def rendered_faces(checks)
          checks.to_h { |check| [ check.id, RenderedFace.of(check) ] }
        end

        def printable_batch_checks(include_printed:, reviewed:)
          scope = NonEmployeeCheck
            .where(company_id: current_company_id)
            .active.without_catch_ups
            .where(payment_method: "check")
            .where.not(check_number: [ nil, "" ])
            .includes(:company, :pay_period, :line_items)

          scope = scope.where(printed_at: nil) unless include_printed

          if params.key?(:ids)
            ids = Array(params[:ids]).map { |id| Integer(id) }
            # Every check asked for must say what was reviewed.
            raise ReviewedCheckState::Missing unless ids.uniq.sort == reviewed.map(&:id).sort

            scope = ids.empty? ? scope.none : scope.where(id: ids)
          elsif params[:pay_period_id].present?
            pay_period = resolve_pay_period(params[:pay_period_id])
            return [] if performed?

            scope = scope.where(pay_period_id: pay_period.id)
          else
            raise ArgumentError, "pay_period_id or ids is required"
          end

          order_checks_for_print(scope).to_a
        end

        def order_checks_for_print(scope)
          scope.order(Arel.sql(
            "CASE WHEN non_employee_checks.check_number ~ '^[0-9]+$' THEN 0 ELSE 1 END ASC, " \
            "CASE WHEN non_employee_checks.check_number ~ '^[0-9]+$' THEN CAST(non_employee_checks.check_number AS integer) ELSE NULL END ASC, " \
            "non_employee_checks.check_number ASC, non_employee_checks.id ASC"
          ))
        end

        def non_employee_batch_filename(checks)
          pay_period = checks.find(&:pay_period)&.pay_period
          date_token = pay_period&.pay_date&.strftime("%Y-%m-%d") || Date.current.strftime("%Y-%m-%d")
          "non_employee_checks_#{date_token}.pdf"
        end

        def combine_pdfs(pdf_binaries)
          return pdf_binaries.first if pdf_binaries.size == 1

          require "combine_pdf"
          combined = CombinePDF.new
          pdf_binaries.each { |data| combined << CombinePDF.parse(data) }
          combined.to_pdf
        rescue LoadError
          raise
        rescue StandardError => e
          raise ArgumentError, "Failed to merge non-employee check PDFs: #{e.message}"
        end

        MEMBER_INCLUDES = %i[edits line_items pay_period created_by paid_by payroll_liability_check_allocations non_employee_check_supersession].freeze

        def set_check
          # Preload :edits so check_payload's `edit_count: check.edits.size`
          # uses the loaded association instead of issuing a per-request COUNT.
          @check = NonEmployeeCheck
            .includes(*MEMBER_INCLUDES)
            .find_by(id: params[:id], company_id: current_company_id)
          return if @check

          render json: { error: "Check not found" }, status: :not_found
        end

        def check_params
          permitted = params.require(:non_employee_check).permit(
            :pay_period_id, :payable_to, :amount, :check_type,
            :memo, :description, :reference_number, :check_number,
            :payment_period_type, :tax_year, :tax_quarter, :tax_month,
            :due_date, :payment_date, :confirmation_number, :payment_method,
            line_items_attributes: [
              :id, :description, :reference_number, :service_period,
              :amount, :position, :_destroy
            ]
          )

          # Coerce blank values to nil for all optional text fields. The Edit
          # modal always sends the full payload, so untouched-and-unset
          # fields arrive as "" rather than being omitted. Two reasons this
          # matters:
          #
          # 1. `check_number` — Postgres treats "" as NOT NULL, so the
          #    partial unique index `WHERE check_number IS NOT NULL` fires
          #    on the *second* check in the same company saved through the
          #    modal — even for an unrelated edit — raising
          #    `ActiveRecord::RecordNotUnique` → 500. Normalising to nil
          #    matches the partial index and the model-level `allow_nil`.
          #
          # 2. `memo` / `description` / `reference_number` — without
          #    coercion, a DB row with a true `nil` value gets overwritten
          #    with `""` on a no-op edit, causing `audit_snapshot` to
          #    diff `nil → ""` and create a spurious audit entry for a
          #    field the operator never touched.
          BLANKABLE_TEXT_FIELDS.each do |field|
            permitted[field] = nil if permitted.key?(field) && permitted[field].blank?
          end
          # The number is checked stripped, so save it stripped (" 3146 "
          # becomes "3146"; leading zeros stay, "003146" is kept as typed).
          permitted[:check_number] = permitted[:check_number].strip if permitted[:check_number].is_a?(String)

          permitted
        end

        def liability_entry_ids_param
          Array(params.dig(:non_employee_check, :liability_entry_ids)).map { |id| Integer(id) }.uniq
        rescue ArgumentError, TypeError
          raise ArgumentError, "Liability selections are invalid"
        end

        def locked_field_change?(attrs, fields)
          fields.any? do |field|
            next false unless attrs.key?(field) || attrs.key?(field.to_sym)

            incoming = attrs[field] || attrs[field.to_sym]
            cast = NonEmployeeCheck.type_for_attribute(field).cast(incoming)
            current = @check.public_send(field)
            # check_params strips the incoming number; compare the stored one
            # the same way so stray spaces aren't read as a change.
            next cast.to_s.strip != current.to_s.strip if field.to_s == "check_number"

            cast != current
          end
        end

        # Optional text fields whose blank ("" or whitespace-only) values
        # should be stored as NULL. Centralised so `check_params` and
        # `audit_snapshot` agree on the normalisation.
        # The payroll this check belongs to is on a payment hold.
        class PayRunOnHold < ArgumentError
          attr_reader :code, :pay_period_id

          def initialize(hold, pay_period)
            @code = hold.code if hold.respond_to?(:code)
            @pay_period_id = pay_period.id
            super(hold.message)
          end
        end

        # A check changed between reading it and releasing its PDF.
        class ChangedWhilePreparing < StandardError
          MESSAGE = "This check changed while its PDF was being prepared. Nothing was released. Refresh and try again."

          attr_reader :changed

          def initialize(changed = [])
            @changed = changed
            super(MESSAGE)
          end

          def payload
            { error: message, code: ReviewedCheckState::Changed::CODE, changed: changed }
          end
        end

        UNNUMBERED_DRAFT_MESSAGE = "This check has no number yet. Confirm a check number before previewing or printing it."
        PAID_WITHOUT_NUMBER_MESSAGE = "This payment is marked paid but has no check number, so there is no check to preview or print."
        VOIDED_DELETE_MESSAGE = "A voided check stays in payment history so its check number can't be used again. It can't be deleted."

        BLANKABLE_TEXT_FIELDS = %i[
          check_number memo description reference_number confirmation_number
        ].freeze

        def resolve_pay_period(pay_period_id)
          pay_period = PayPeriod.find_by(id: pay_period_id, company_id: current_company_id)
          return pay_period if pay_period

          render json: { error: "Pay period not found" }, status: :not_found
          nil
        end

        def check_payload(check, edit_count: nil, confirm_destroyed_or_unsent: nil, details: nil)
          recorded = check.remittance_settlement_applications.find { |application| application.state == "active" }
          details ||= NonEmployeeCheckDetails.new(company_id: check.company_id, checks: [ check ])
          {
            id: check.id,
            pay_period_id: check.pay_period_id,
            company_id: check.company_id,
            check_number: check.check_number,
            payable_to: check.payable_to,
            amount: check.amount,
            check_type: check.check_type,
            auto_generated_type: check.auto_generated_type,
            memo: check.memo,
            description: check.description,
            reference_number: check.reference_number,
            payment_period_type: check.payment_period_type,
            tax_year: check.tax_year,
            tax_quarter: check.tax_quarter,
            tax_month: check.tax_month,
            due_date: check.due_date,
            payment_date: check.payment_date,
            effective_payment_date: check.effective_payment_date,
            confirmation_number: check.confirmation_number,
            payment_method: check.payment_method,
            issued_outside_app: check.issued_outside_app?,
            # Recorded through the paper-check catch-up: its preview carries
            # the HISTORICAL RECORD watermark, even without a check number.
            caught_up: check.caught_up?,
            catch_up: check.current_catch_up&.as_json(only: %i[id confirmed_by note assumed_date original_date recorded_by_id created_at]),
            # Any catch-up, reversed ones included, keeps the payment: destroy
            # refuses it, so the page offers Void instead of Delete.
            catch_up_history: details.catch_up_history?(check),
            paid_at: check.paid_at,
            paid_by_id: check.paid_by_id,
            paid_by_name: check.paid_by&.name,
            liability_payment: check.payroll_liability_check_allocations.any?,
            liability_allocated_amount: check.payroll_liability_check_allocations.sum(&:amount).to_f,
            line_items: check.line_items.map { |line_item| line_item_payload(line_item) },
            print_count: check.print_count,
            printed_at: check.printed_at,
            prepared_at: check.prepared_at,
            voided: check.voided,
            void_reason: check.void_reason,
            voided_at: check.voided_at,
            check_status: check.check_status,
            # The page's one status vocabulary (NonEmployeeCheckListQuery).
            list_status: details.status(check),
            check_exposure_recorded: details.exposure_recorded?(check),
            # Why it exists: the pay run it came from, with its dates.
            pay_period: check.pay_period && {
              id: check.pay_period.id,
              start_date: check.pay_period.start_date,
              end_date: check.pay_period.end_date,
              pay_date: check.pay_period.pay_date
            },
            # Who marked it printed, where the audit log has it (nil: not recorded).
            printed_by_name: details.printed_by(check),
            # Who paid, only when recorded proof establishes it; paid_by_name is
            # the staff member who recorded it as paid.
            payer: details.payer(check),
            supersession: check.non_employee_check_supersession && {
              payroll_item_id: check.non_employee_check_supersession.payroll_item_id,
              payroll_check_number: check.non_employee_check_supersession.verified_facts["payroll_check_number"],
              reason: check.non_employee_check_supersession.reason,
              linked_at: check.non_employee_check_supersession.created_at
            },
            edit_count: edit_count_for(check, override: edit_count),
            created_by_id: check.created_by_id,
            created_by_name: check.created_by&.name,
            created_at: check.created_at,
            updated_at: check.updated_at,
            # The saved version a page sends back with what it reviewed
            # (ReviewedCheckState): updated_at to the microsecond.
            version: check.review_version
          }.tap do |payload|
            if recorded
              payload[:remittance_settlement_id] = recorded.settlement_id
            elsif confirm_destroyed_or_unsent.nil? ? check.duplicate_remittance_reservation_voidable? : confirm_destroyed_or_unsent
              payload[:confirm_destroyed_or_unsent] = true
            end
          end
        end

        def check_number_value(attrs)
          attrs["check_number"] || attrs[:check_number]
        end

        # Only a paper check has a check number. An edit that would leave an
        # electronic payment (ACH, EFTPS, wire, card, cash, other) with one is
        # refused before anything is written. A stored number on an older
        # electronic payment is left alone unless the edit names the number
        # or the method.
        def refuse_number_on_electronic_payment!(check, attrs)
          return unless attrs.key?("check_number") || attrs.key?("payment_method")

          method = attrs.key?("payment_method") ? attrs["payment_method"].to_s : check.payment_method
          number = attrs.key?("check_number") ? check_number_value(attrs) : check.check_number
          return if method == "check" || number.to_s.strip.blank?

          raise ArgumentError, "Only paper checks have a check number. Clear the check number for this electronic payment."
        end

        def validate_check_number_assignment!(check_number, excluding_non_employee_check_id:)
          return if check_number.blank?

          normalized = check_number.to_s
          raise ArgumentError, "Check number must be numeric" unless normalized.match?(/\A\d+\z/)
          raise ArgumentError, "Check number must be greater than 0" if normalized.to_i < 1
          raise ArgumentError, "Check number cannot exceed 9,999,999" if normalized.to_i > 9_999_999

          # By number identity (CheckNumberIdentity): a padded copy is the
          # same number. The message names the record that holds it.
          CheckNumberConflict.find!(company: Company.find(current_company_id), number: normalized,
            excluding_non_employee_check_ids: Array(excluding_non_employee_check_id))
        end

        # How saving number moves the client's next check number, checked
        # under the check write lock with the company reloaded. Keeping the
        # suggested number moves the counter one past it without asking;
        # any other number at or above the counter asks first (the prompt
        # payroll checks use); a lower free number leaves it alone. A
        # suggestion that went stale asks again with the new one. Returns an
        # object to confirm! before saving and apply! after, or nil.
        def plan_check_number!(company, number, excluding_non_employee_check_id:)
          # A blank number moves nothing, but a counter confirmation sent
          # along must still match the counter as it is now.
          if number.blank?
            advance = NextCheckNumberAdvance.new(company:, numbers: [], **NextCheckNumberAdvance.confirmation_from(params))
            return CurrentConfirmation.new(advance)
          end

          number = number.to_s.strip
          # Only a suggestion the request says it showed and kept counts as
          # accepted; a typed number that happens to equal the current
          # suggestion asks like any other number above the counter.
          seen = submitted_suggestion
          kept = seen.present? && CheckNumberIdentity.same?(number, seen)
          if kept
            current = CheckNumberSuggestion.peek(company)
            unless current.present? && CheckNumberIdentity.same?(number, current)
              validate_check_number_format!(number)
              raise CheckNumberSuggestion::Changed.new(seen: seen, suggested: current)
            end
          end
          validate_check_number_assignment!(number, excluding_non_employee_check_id:)
          if kept
            # A counter confirmation sent along must still match the counter
            # as it is now, under the lock.
            NextCheckNumberAdvance.new(company:, numbers: [], **NextCheckNumberAdvance.confirmation_from(params)).verify_current!
            return AcceptedSuggestion.new(->(payment) {
              CheckNumberSuggestion.accept!(company:, number: CheckNumberIdentity.numeric(number), actor: current_user, request:,
                non_employee_check_id: payment.id)
            })
          end

          advance = NextCheckNumberAdvance.new(company:, numbers: [ number ], **NextCheckNumberAdvance.confirmation_from(params))
          ConfirmedAdvance.new(advance, ->(payment) {
            advance.apply!(actor: current_user, pay_period_id: payment.pay_period_id, reason: "Saved a check number on Payments",
              non_employee_check_id: payment.id,
              ip_address: request.remote_ip, user_agent: request.user_agent, request_id: request.request_id)
          })
        end

        CurrentConfirmation = Struct.new(:advance) do
          def confirm!
            advance.verify_current!
          end

          def apply!(_payment); end
        end

        AcceptedSuggestion = Struct.new(:applier) do
          def confirm!; end

          def apply!(payment)
            applier.call(payment)
          end
        end

        ConfirmedAdvance = Struct.new(:advance, :applier) do
          def confirm!
            advance.confirm!
          end

          def apply!(payment)
            applier.call(payment)
          end
        end

        # Runs block without letting the audits it records stand in for the
        # request's default audit record.
        def keeping_default_audit
          previous = Current.domain_audit_recorded
          yield
        ensure
          Current.domain_audit_recorded = previous
        end

        # The suggested number the form showed, as digits; nil for anything
        # else (blank, booleans, arrays, objects).
        def submitted_suggestion
          value = params[:suggested_check_number]
          value = value.to_s if value.is_a?(Integer)
          value.strip.presence if value.is_a?(String)
        end

        def validate_check_number_format!(number)
          raise ArgumentError, "Check number must be numeric" unless number.match?(/\A\d+\z/)
        end

        # A check's number can't be cleared once the check is prepared,
        # printed, paid or reconciled, and can't be changed once it is
        # printed, paid or reconciled. Renumbering a prepared, unprinted
        # check to match the physical stock stays allowed (its old package
        # no longer counts).
        def refuse_locked_check_number_change!(check, new_number)
          reconciled = check.check_reconciliation_events.exists?
          if new_number.blank?
            if check.prepared_at.present? || check.printed? || check.paid_at.present? || reconciled
              raise ArgumentError, "This check's number can't be cleared because the check is already prepared, printed, paid or reconciled. Void it instead if it won't be used."
            end
          elsif check.printed? || check.paid_at.present? || reconciled
            # Also when the check has no number yet: a printed, paid or
            # reconciled check never gets one afterwards.
            raise ArgumentError, "This check's number can't be changed because the check is already printed, paid or reconciled. Void it and create a new check instead."
          end
        end

        # A new payment that looks like a second copy of an active one is
        # created only with a reason. Returns the matching payment when the
        # person answered "Create anyway".
        # The possible duplicates this save was answered for, or none. Asks
        # (409) when there are matches and no reason, and asks again when the
        # answer was given for other matches or other payment details (see
        # NonEmployeeCheckDuplicateFinder::Found). Read under the check write
        # lock, so a matching payment saved meanwhile is seen.
        def refuse_unanswered_duplicate!(check)
          return [] unless check.valid?

          finder = NonEmployeeCheckDuplicateFinder.new(check)
          matches = finder.matches
          return [] if matches.empty?
          if duplicate_override_reason.blank?
            raise NonEmployeeCheckDuplicateFinder::Found.new(matches, token: finder.token(matches, user: current_user))
          end

          NonEmployeeCheckDuplicateFinder.verify_answer!(check, answer_token: params[:duplicate_override_token], user: current_user)
        end

        # Only a nonblank String counts as a reason; booleans, numbers,
        # arrays and objects do not.
        def duplicate_override_reason
          value = params[:duplicate_override_reason]
          value.strip.presence if value.is_a?(String)
        end

        def record_duplicate_override!(check, matches, action: "non_employee_checks#duplicate_created")
          existing = matches.first
          AuditLog.record!(
            user: current_user, organization_id: check.company.organization_id, company_id: check.company_id,
            action:, record_type: "non_employee_checks", record_id: check.id,
            subject_name: check.payable_to,
            metadata: { existing_non_employee_check_id: existing.id, existing_check_number: existing.check_number,
                        existing_non_employee_check_ids: matches.map(&:id).sort,
                        amount: check.amount.to_s, reason: duplicate_override_reason },
            ip_address: request.remote_ip, user_agent: request.user_agent, request_id: request.request_id,
            event_category: "activity"
          )
        end

        def sync_transmittal_check_number!(check)
          return unless check.pay_period

          transmittal = check.pay_period.transmittal
          return unless transmittal

          numbers = (transmittal.non_employee_check_numbers || {}).stringify_keys
          if check.check_number.present?
            numbers[check.id.to_s] = check.check_number
          else
            numbers.delete(check.id.to_s)
          end

          transmittal.update!(non_employee_check_numbers: numbers)
        end

        # Resolves `edit_count` without re-querying when callers can do
        # better. Three cases, in priority order:
        #
        # 1. `override`: caller supplied a pre-computed count (e.g. the
        #    `index` endpoint's bulk group-count map). Used as-is.
        # 2. `check.edits.loaded?`: the `:edits` association is already in
        #    memory (loaded by `set_check`). Use the in-memory size — no
        #    SQL fires.
        # 3. Fallback: issue a single SELECT COUNT. This covers
        #    post-mutation reload paths (`mark_printed`, `void_check`)
        #    where `@check.reload` evicts the preloaded association.
        #
        # Previously this just called `check.edits.size`, which on case
        # (3) issued a per-request COUNT — Greptile's flagged N+1.
        def edit_count_for(check, override: nil)
          return override if override
          return check.edits.size if check.edits.loaded?
          check.edits.count
        end

        def edit_payload(edit)
          {
            id: edit.id,
            edited_by_id: edit.edited_by_id,
            edited_by_name: edit.edited_by_name,
            before: edit.before,
            after: edit.after,
            changed_fields: edit.changed_fields,
            reason: edit.reason,
            created_at: edit.created_at
          }
        end

        def line_item_payload(line_item)
          {
            id: line_item.id,
            description: line_item.description,
            reference_number: line_item.reference_number,
            service_period: line_item.service_period,
            amount: line_item.amount,
            position: line_item.position
          }
        end

        # Builds a stable hash of the audited fields with normalized types so
        # the diff between before/after isn't muddied by formatting (e.g.
        # BigDecimal vs Float, nil vs "").
        def audit_snapshot(check)
          AUDITED_FIELDS.each_with_object({}) do |field, snapshot|
            value = if field == "line_items"
              check.line_items.map { |item|
                {
                  "description" => item.description,
                  "reference_number" => item.reference_number,
                  "service_period" => item.service_period,
                  "amount" => item.amount.to_d.to_s("F"),
                  "position" => item.position
                }
              }
            else
              check.public_send(field)
            end
            # `BigDecimal#to_s` defaults to engineering notation (e.g.
            # "0.12550e3" for 125.50) which is unreadable in audit JSONB
            # and hard to inspect in psql. `to_s("F")` forces fixed-point
            # decimal notation ("125.5"), which matches what the UI
            # renders. `Numeric#to_s` (Float/Integer) is left as-is —
            # those already produce human-readable output. Comparison
            # via `changed_fields` is unaffected: identical inputs still
            # produce identical strings.
            value = if value.is_a?(BigDecimal)
              value.to_s("F")
            elsif value.is_a?(Numeric)
              value.to_s
            else
              value
            end
            snapshot[field] = value
          end
        end

        def changed_fields(before, after)
          # Treat nil and "" as equivalent for the optional text fields so
          # we don't log a spurious `field: null → ""` change when the
          # operator never touched it. `check_params` now coerces blanks
          # to nil to keep stored data clean, but an internal-service or
          # console caller could still write "" — this comparison
          # normalisation makes the audit trail robust either way.
          # Snapshots themselves remain honest (nil stays nil) so the
          # audit log never claims a value was "" when the DB had nil.
          AUDITED_FIELDS.select do |field|
            normalize_for_diff(field, before[field]) != normalize_for_diff(field, after[field])
          end
        end

        def record_non_employee_check_audit!(check:, before_snapshot:, after_snapshot:, changed:, reason:)
          AuditLog.record!(
            user: current_user,
            organization_id: check.company.organization_id,
            company_id: check.company_id,
            action: "non_employee_checks#updated",
            record_type: "non_employee_checks",
            record_id: check.id,
            subject_name: check.payable_to,
            metadata: {
              changed_fields: changed,
              before_values: before_snapshot.slice(*changed),
              after_values: after_snapshot.slice(*changed),
              reason: reason
            }.compact,
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id,
            event_category: "activity"
          )
        end

        def normalize_for_diff(field, value)
          return "" if value.nil? && BLANKABLE_TEXT_FIELDS.include?(field.to_sym)
          value
        end
      end
    end
  end
end
