# frozen_string_literal: true

module PayrollSubmissions
  # Projects immutable client evidence into a review. Decisions are retained only
  # inside the successful import transaction, together with the payroll writes.
  class ImportChanges
    attr_reader :review_decisions

    def initialize(submission:, pay_period:, session: nil)
      @submission = submission
      @period = pay_period
      @session = session
      @review_decisions = []
      @paid_leave = PaidLeaveReview.new(submission: submission, pay_period: pay_period)
    end

    def proposals(source_rows: [], extra_hours_source_rows: source_rows, lock_paychecks: false)
      period_config = extra_hours_period_config
      paychecks = lock_paychecks ? @period.payroll_items.lock : @period.payroll_items
      submitted = @submission.change_rows.each_with_index.filter_map do |row, index|
        next unless %w[owner_pay extra_hours paid_leave].include?(row["kind"]) && ChangeRows.answered?(row)
        next if legacy_manual_row?(row)

        employee = Employee.find_by(company_id: @period.company_id, id: row["employee_id"])
        existing = paychecks.find_by(employee_id: employee.id) if employee
        next paid_leave_proposal(row, index, employee, existing, source_rows + extra_hours_source_rows) if row["kind"] == PaidLeaveReview::KIND

        # Everything else is worked out as if the client's paid time off,
        # which goes on last, were not there.
        saved = PayrollIntake::ClientPaidLeave.without(existing)
        rate = active_rate(employee, row) if row["kind"] == "extra_hours"
        previous = saved&.custom_columns_data.to_h.fetch("client_change_evidence", {}).to_h
        # With two file rows for one person, extra hours go on the included row.
        files = row["kind"] == "extra_hours" ? source_rows + extra_hours_source_rows : source_rows
        source = files.find { |item| item[:employee_id].to_s == row["employee_id"].to_s }
        in_files = ExtraHoursPaycheck.file_row?(source)
        pay = pay_state(existing, source)
        error = availability_error(row, employee, rate)
        extra_context = if row["kind"] == "extra_hours"
          error ||= ExtraHoursPaycheck.refusal(item: existing, employee: employee, pay_period: @period, source_row: source, submission: @submission)
          reviewed_source = extra_hours_source(source, row, saved, employee)
          PayrollIntake::ExtraHoursPolicy.proposal_context(
            employee: employee,
            pay_period: @period,
            period_config: period_config,
            source_row: reviewed_source,
            existing_item: saved,
            change_row: row,
            rate: rate
          ).tap do |context|
            context[:in_files] = in_files
            context[:saved_paycheck_fingerprint] = ExtraHoursPaycheck.fingerprint(existing) unless in_files
            if reviewed_source[:payroll_setup_only]
              context[:selected_wage_rate_id] = reviewed_source[:selected_wage_rate_id]
              context[:wage_rate_needs_review] = reviewed_source[:wage_rate_needs_review]
            end
          end
        else
          {}
        end
        { change_index: index, kind: row["kind"], label: label_for(row), employee_id: row["employee_id"], employee_name: employee&.full_name,
          standing_change_id: row["standing_change_id"], revision: @submission.revision,
          previous_value: previous["reviewed_value"], amount: row["amount"], hours: row["hours"], employee_wage_rate_id: row["employee_wage_rate_id"],
          wage_rate_label: rate&.label, wage_rate: rate&.rate&.to_s("F"), rate_source: row["rate_source"], error: error,
          overwrite_required: (row["kind"] != "extra_hours" || in_files) && overwrite_required?(existing),
          saved_regular_hours: previous["kind"] == "extra_hours" ? previous["baseline_regular_hours"] : existing&.hours_worked&.to_s("F"),
          saved_overtime_hours: (previous["kind"] == "extra_hours" && previous.key?("baseline_overtime_hours")) ? previous["baseline_overtime_hours"] : existing&.overtime_hours&.to_s("F"),
          **extra_context,
          **(row["kind"] == "owner_pay" ? pay.merge(pay_conflict: pay.values.compact.any? { |amount| amount.to_d != row["amount"].to_d }) : {}) }.compact
      end
      submitted + missing_owner_pay(submitted, source_rows)
    end

    def earlier_extra_hours(source_rows:, changes:, lock_paychecks: false)
      file_employee_ids = source_rows.select { |row| ExtraHoursPaycheck.file_row?(row) }.pluck(:employee_id).map(&:to_s).to_set
      change_counts = changes.select { |change| change[:kind] == "extra_hours" }.map { |change| change[:employee_id].to_s }.tally
      prior_items(lock_paychecks: lock_paychecks).filter_map do |item|
        evidence = item.custom_columns_data.to_h["client_change_evidence"].to_h
        next unless evidence["kind"] == "extra_hours"

        employee_key = item.employee_id.to_s
        count = change_counts.fetch(employee_key, 0)
        # Both apply and the screen compare their final choices to these counts.
        # With no new hours, the earlier hours always come off (unless No pay).
        keep_counts = count.zero? ? [] : [ count ]
        keep_counts << 0 if count.positive? && !file_employee_ids.include?(employee_key)
        { employee_id: item.employee_id, employee_name: item.employee.full_name, hours: evidence["reviewed_value"],
          keep_counts: keep_counts }
      end
    end

    def earlier_paid_leave(lock_paychecks: false)
      @paid_leave.earlier(lock_paychecks: lock_paychecks)
    end

    # People whose paid time off is staff's, when the client's answer changed.
    def changed_paid_leave
      @paid_leave.changed_by_staff
    end

    def record_sent_paid_leave!
      @paid_leave.record_sent!
    end

    # What this review decided for each person's vacation or other paid time
    # off: the approved hours by job and rate, or none when they come off.
    def decided_paid_leave
      @paid_leave.decided
    end

    def apply_to(rows, reviewed:, confirmed:, confirmed_removal_ids: nil, confirmed_paid_leave_removal_ids: nil, confirmed_changed_paid_leave_ids: nil, source_rows: rows, source_employee_ids: source_rows.map { |row| row[:employee_id] }, dispositions: [], previewed_baselines: {})
      # The controller holds the pay-period write locks until both import
      # writers finish. Lock the items too before checking their saved inputs.
      changes = proposals(source_rows: rows, extra_hours_source_rows: source_rows, lock_paychecks: true)
      earlier_hours = earlier_extra_hours(source_rows: source_rows, changes: changes, lock_paychecks: true)
      earlier_leave = earlier_paid_leave(lock_paychecks: true)
      @review_decisions = []
      reviewed = Array(reviewed).map { |row| row.to_h.with_indifferent_access }
      previewed_baselines = previewed_baselines.to_h.stringify_keys
      running_extra_hours = {}
      source_employee_ids = source_employee_ids.map(&:to_s).to_set
      included_file_employee_ids = rows.map { |row| row[:employee_id].to_s }.to_set
      changes.select { |change| change[:requires_pay_decision] }.each do |change|
        next if reviewed.any? { |input| input[:change_index].to_s == change[:change_index].to_s }

        exclusions = dispositions.select { |decision| decision.row.employee_id == change[:employee_id] }
        if exclusions.any? && exclusions.all? { |decision| decision.disposition == "excluded" }
          reviewed << { change_index: change[:change_index], decision: "no_pay", reason: exclusions.map(&:reason).uniq.join("; ") }.with_indifferent_access
        else
          left_out = source_employee_ids.include?(change[:employee_id].to_s) && !included_file_employee_ids.include?(change[:employee_id].to_s)
          hint = left_out ? " To use the workbook's pay, include #{change[:employee_name]}'s file row instead of deferring it." : ""
          raise ArgumentError, "#{change[:employee_name]}: earlier client owner pay is no longer selected. Enter new pay in this review, or choose No pay this period / Exclude from payroll and record a reason.#{hint}"
        end
      end
      if changes.any? && !ActiveModel::Type::Boolean.new.cast(confirmed)
        raise ArgumentError, "Confirm the amounts and hours from the client's changes before applying."
      end
      unless reviewed.map { |row| row[:change_index].to_s }.sort == changes.map { |row| row[:change_index].to_s }.sort
        raise ArgumentError, "Review every owner-pay, extra-hours and vacation change before applying."
      end
      changes.each do |change|
        input = reviewed.find { |value| value[:change_index].to_s == change[:change_index].to_s }
        decision = input[:decision].presence || "apply"
        allowed = change[:requires_pay_decision] ? %w[apply no_pay] : %w[apply decline]
        raise ArgumentError, "Choose a valid pay decision for #{change[:employee_name]}." unless allowed.include?(decision)
        reason = input[:reason].to_s.strip
        if %w[decline no_pay].include?(decision)
          raise ArgumentError, "Enter a reason (up to 1000 characters) for #{decision == "no_pay" ? "no pay this period for" : "declining"} #{change[:employee_name]}." unless reason.present? && reason.length <= 1000

          if decision == "no_pay"
            rows.reject! { |row| row[:employee_id].to_s == change[:employee_id].to_s }
          end
          @review_decisions << change.merge(decision: decision, reason: reason)
          next
        end
        employee_key = change[:employee_id].to_s
        raise ArgumentError, change[:error] if change[:error]

        if change[:kind] == PaidLeaveReview::KIND
          @review_decisions << change.merge(decision: decision, **@paid_leave.approve!(change, input, previewed: previewed_baselines))
          next
        end

        if rows.none? { |row| row[:employee_id].to_s == employee_key } && !source_employee_ids.include?(employee_key)
          employee = Employee.find_by!(id: change[:employee_id], company_id: @period.company_id)
          rows << PayrollImport::ImportService.new(@period).client_change_preview(employee)
        end
        matches = rows.select { |row| row[:employee_id].to_s == change[:employee_id].to_s }
        raise ArgumentError, "#{change[:employee_name]} must have exactly one included import row. Resolve the client change before applying." unless matches.one?

        row = matches.sole
        if change[:kind] == "owner_pay"
          value = input[:amount].to_s
          unless value.match?(/\A\d{1,9}(\.\d{1,2})?\z/) && value.to_d.positive? && value.to_d <= 10_000_000
            raise ArgumentError, "Enter a valid amount greater than zero for #{change[:employee_name]}."
          end
          if !change[:requires_pay_decision] && value.to_d != change[:amount].to_d
            reason = input[:reason].to_s.strip
            raise ArgumentError, "Enter a reason (up to 1000 characters) for changing #{change[:employee_name]}'s client entry." unless reason.present? && reason.length <= 1000
          end
          apply_owner_pay!(row, change, input, value)
          row[:client_change_evidence] = change.merge(submission_id: @submission.id, reviewed_value: value) if row.dig(:period_pay_evidence, :source_type) == "client_submission"
          applied_value = row[:period_pay].presence || change[:saved_period_pay] || value
          @review_decisions << change.merge(decision: decision, reviewed_value: value, applied_value: applied_value, pay_choice: input[:pay_choice], reason: input[:reason])
        else
          refuse_other_duplicate_row!(change, row, source_rows)
          verify_extra_hours_baseline!(change, input, previewed_baselines)
          running_state = running_extra_hours[employee_key]
          unless running_state
            running_state = {
              regular_hours: change[:baseline_regular_hours].to_d,
              overtime_hours: change[:baseline_overtime_hours].to_d,
              week1_hours: change[:baseline_week1_hours].to_d,
              week2_hours: change[:baseline_week2_hours].to_d,
              total_hours: 0.to_d,
              total_delta_regular: 0.to_d,
              total_delta_overtime: 0.to_d,
              total_gross_delta: 0.to_d,
              line_hours: {},
              entries: []
            }
            running_extra_hours[employee_key] = running_state
          end

          # The first change names the job of a worker with no file row; later ones only add their own hours.
          if row[:payroll_setup_only] && (row[:selected_wage_rate_id].blank? || row[:wage_rate_needs_review])
            row.merge!(change.slice(:selected_wage_rate_id, :wage_rate_needs_review))
          end
          extra_outcome = apply_extra_hours!(row, change, input, running_state: running_state)
          value = extra_outcome.fetch(:reviewed_value)
          evidence_details = extra_outcome.fetch(:evidence)
          running_state[:entries] << evidence_details.merge(
            change_index: change[:change_index],
            employee_wage_rate_id: change[:employee_wage_rate_id],
            reviewed_value: value
          )
          if running_state[:entries].one?
            row[:client_change_evidence] = change.merge(submission_id: @submission.id, reviewed_value: value, **evidence_details)
          else
            row[:client_change_evidence] = change.merge(
              submission_id: @submission.id,
              reviewed_value: PayrollIntake::ExtraHoursPolicy.format_hours(running_state[:total_hours]),
              hours_mode: evidence_details[:hours_mode],
              delta_regular_hours: running_state[:total_delta_regular].to_s("F"),
              delta_overtime_hours: running_state[:total_delta_overtime].to_s("F"),
              resulting_regular_hours: running_state[:regular_hours].to_s("F"),
              resulting_overtime_hours: running_state[:overtime_hours].to_s("F"),
              gross_pay_delta: format("%.2f", running_state[:total_gross_delta]),
              entries: running_state[:entries]
            )
          end
          @review_decisions << change.merge(decision: decision, reviewed_value: value, applied_value: value, reason: input[:reason], **evidence_details)
        end
      end
      apply_earlier_extra_hours_review!(rows, earlier_hours, confirmed_removal_ids, dispositions)
      @paid_leave.apply_to!(rows, earlier: earlier_leave, decisions: @review_decisions,
        confirmed_removal_ids: confirmed_paid_leave_removal_ids, confirmed_changed_ids: confirmed_changed_paid_leave_ids,
        source_employee_ids: source_employee_ids)
      rows
    end

    # Called only inside the successful import transaction. Match the worksheet's
    # exclusion semantics: remove the paycheck item, keep a reasoned roster exclusion.
    def apply_period_decisions!(actor:)
      apply_entry_resolutions!
      @review_decisions.each do |decision|
        if decision[:decision] == "no_pay"
          # Keep an exclusion staff already recorded; only one this decision
          # creates may later be undone by a client revision.
          unless @period.pay_period_excluded_employees.exists?(employee_id: decision[:employee_id])
            exclusion = @period.pay_period_excluded_employees.create!(employee_id: decision[:employee_id], reason: decision[:reason], excluded_by: actor)
            decision[:exclusion_id] = exclusion.id
          end
          # Invalidate an approval before the paycheck (and its frozen loan
          # schedule lines) is removed, as PayrollItemsController#destroy does.
          @period.invalidate_calculation!(reason: "Owner excluded after a reviewed no-pay decision.")
          begin
            @period.payroll_items.where(employee_id: decision[:employee_id]).find_each(&:destroy!)
          rescue ActiveRecord::RecordNotDestroyed, ActiveRecord::DeleteRestrictionError
            raise ArgumentError, "#{decision[:employee_name]} already has a check, payment or tax record on this pay run. Resolve it before choosing No pay this period."
          end
        elsif decision[:decision] == "apply" && decision[:kind] == "owner_pay"
          managed_owner_exclusion(decision[:employee_id])&.destroy!
        end
      end
    end

    def restorable_owner_ids
      @submission.change_rows.filter_map do |row|
        row["employee_id"].to_i if row["kind"] == "owner_pay" && ChangeRows.answered?(row) && managed_owner_exclusion(row["employee_id"])
      end
    end

    # Owners this review leaves without a paycheck, with the reason: a new no-pay
    # decision, or an earlier no-pay exclusion kept because restored pay was declined.
    def unpaid_owners
      restored = @review_decisions.filter_map { |decision| decision[:employee_id].to_i if decision[:decision] == "apply" && decision[:kind] == "owner_pay" }
      kept = (restorable_owner_ids - restored).index_with { |id| managed_owner_exclusion(id).reason }
      kept.merge(@review_decisions.select { |decision| decision[:decision] == "no_pay" }.to_h { |decision| [ decision[:employee_id].to_i, decision[:reason] ] })
    end

    def manual_review_warnings
      @submission.change_rows.filter_map do |row|
        next unless legacy_manual_row?(row) && !row["skipped"]

        row["kind"] == "owner_pay" ?
          "Legacy owner pay uses a total/each amount. Enter each owner's own period pay manually; no split is inferred." :
          "Legacy extra hours have no saved job. Enter and check these hours on the worksheet; no job or rate is inferred."
      end.concat(stale_none_rows.map { |row| stale_none_warning(row) }).uniq
    end

    private

    def label_for(row)
      ChangeRows.label_for(row["kind"], source_type: @period.company.portal_submittable_intake_descriptor&.key)
    end

    def paid_leave_proposal(row, index, employee, item, files)
      source = files.find { |file_row| file_row[:employee_id].to_s == row["employee_id"].to_s }
      { change_index: index, kind: row["kind"], label: label_for(row), employee_id: row["employee_id"], employee_name: employee&.full_name, revision: @submission.revision,
        **@paid_leave.proposal(row, employee: employee, item: item, source: source, availability_error: availability_error(row, employee)) }.compact
    end

    def apply_earlier_extra_hours_review!(rows, earlier_hours, confirmed_removal_ids, dispositions)
      decisions_by_employee = @review_decisions.group_by { |decision| decision[:employee_id].to_i }
      removals = earlier_hours.reject do |entry|
        decisions = decisions_by_employee.fetch(entry[:employee_id], [])
        applied = decisions.count { |decision| decision[:kind] == "extra_hours" && decision[:decision] == "apply" }
        decisions.any? { |decision| decision[:decision] == "no_pay" } || entry[:keep_counts].include?(applied)
      end
      confirmed_ids = Array(confirmed_removal_ids).map(&:to_s).to_set
      expected_ids = removals.map { |entry| entry[:employee_id].to_s }.to_set
      unless confirmed_ids == expected_ids
        missing = removals.reject { |entry| confirmed_ids.include?(entry[:employee_id].to_s) }
        if missing.any?
          message = "Confirm that you want to remove earlier extra hours for #{missing.pluck(:employee_name).to_sentence} before applying."
          message.prepend("Reload this page and check the client changes again. ") if confirmed_removal_ids.nil?
          raise ArgumentError, message
        end

        raise ArgumentError, "The list of earlier extra hours to remove changed. Check the current list before applying."
      end

      # A generated setup row must not write a paycheck after staff decline
      # all that person's changes. Record the decline on the intake row too.
      rows.reject! do |row|
        next false if ExtraHoursPaycheck.file_row?(row)

        # Approved paid time off for the same person is added after this.
        decisions = decisions_by_employee.fetch(row[:employee_id].to_i, []).reject { |decision| decision[:kind] == PaidLeaveReview::KIND }
        next false unless decisions.any? { |decision| decision[:kind] == "extra_hours" }
        next false unless decisions.all? { |decision| decision[:decision] == "decline" }

        dispositions.select { |decision| decision.included? && decision.row.employee_id == row[:employee_id].to_i }.each do |decision|
          decision.disposition = "excluded"
          decision.reason = decisions.pluck(:reason).uniq.join("; ")
        end
        true
      end

      # An included row replaces the old hours itself. Otherwise restore only
      # the hours before the client entry, leaving the saved amounts alone.
      removals.each do |entry|
        next if rows.any? { |row| row[:employee_id].to_i == entry[:employee_id] }

        rows << { employee_id: entry[:employee_id], restore_client_hours_only: true }
      end
    end

    # Revision-owned resolutions are replaced transactionally with the payroll writes.
    # Staff resolutions are never removed by a client revision.
    def apply_entry_resolutions!
      PayrollEntryResolution.where(pay_period: @period).find_each do |resolution|
        next unless resolution.source_evidence["submission_id"].present?

        source = PayrollSubmission.find_by(id: resolution.source_evidence["submission_id"])
        resolution.destroy! if source&.payroll_submission_period_id == @submission.payroll_submission_period_id
      end
      @submission.change_rows.each do |row|
        next unless row["standing_change_id"] && row["skipped"]

        field = current_none_field(row)
        unless field
          @review_decisions << row.symbolize_keys.merge(decision: "stale_none", reason: stale_none_warning(row), revision: @submission.revision)
          next
        end

        resolution = PayrollEntryResolution.find_or_initialize_by(pay_period: @period, payroll_standing_change: field)
        next if resolution.persisted? # Preserve an explicit staff answer.

        resolution.update!(employee_id: field.employee_id, note: row["note"],
          source_evidence: { submission_id: @submission.id, revision: @submission.revision })
      end
    end

    def current_none_field(row)
      field = PayrollStandingChange.find_by(id: row["standing_change_id"], company_id: @period.company_id)
      field if field && field.active? && field.allow_none? && field.employee_id == row["employee_id"] && field.kind == row["kind"] && field.employee_wage_rate_id == row["employee_wage_rate_id"] && field.availability_error(rates_on: @period.end_date).nil?
    end

    def stale_none_rows
      @submission.change_rows.select { |row| row["standing_change_id"] && row["skipped"] && !current_none_field(row) }
    end

    def stale_none_warning(row)
      label = row["label"].presence || "Configured entry ##{row['standing_change_id']}"
      "The client answered None for '#{label}', but None is no longer allowed or the entry is unavailable. None was not applied. Enter the value or ask the client."
    end

    def missing_owner_pay(submitted, source_rows)
      prior_items.filter_map do |item|
        next unless item.custom_columns_data.to_h.dig("client_change_evidence", "kind") == "owner_pay"
        # A deliberate worksheet/review save clears period-pay provenance and
        # already supplies a fresh staff amount, even if the client tag remains.
        next unless item.custom_columns_data.to_h.dig("period_pay_evidence", "source_type") == "client_submission"
        next if submitted.any? { |change| change[:kind] == "owner_pay" && change[:employee_id].to_s == item.employee_id.to_s }
        # A corrected workbook with this owner's pay supplies the new amount.
        next if pay_state(nil, source_rows.find { |row| row[:employee_id].to_s == item.employee_id.to_s })[:workbook_period_pay]

        { change_index: -item.employee_id, kind: "owner_pay", label: ChangeRows::LABELS["owner_pay"], employee_id: item.employee_id,
          employee_name: item.employee.full_name, requires_pay_decision: true,
          overwrite_required: overwrite_required?(item),
          error: availability_error({ "kind" => "owner_pay" }, item.employee) }.compact
      end
    end

    # A reviewed-hours row is replaced without asking only by its own source;
    # a row another source or a person saved asks first, as source rows do.
    def overwrite_required?(item)
      return false if item.blank?
      return true unless item.tracks_reviewed_hours?

      @session.present? && PayrollIntake::ApplyService.replaces_other_source?(item, @session.source_type)
    end

    # An unrelated worksheet exclusion must never be undone by a client revision.
    def managed_owner_exclusion(employee_id)
      exclusion = @period.pay_period_excluded_employees.find_by(employee_id: employee_id)
      return unless exclusion

      managed = PayrollImportRecord.where(pay_period_id: @period.id, status: "applied").any? do |record|
        record.raw_data.to_h.fetch("client_change_decisions", []).any? do |decision|
          decision["decision"] == "no_pay" && decision["employee_id"].to_s == employee_id.to_s && decision["exclusion_id"] == exclusion.id && decision["reason"] == exclusion.reason
        end
      end
      exclusion if managed
    end

    # Hours on the worksheet apart from any earlier client contribution.
    def own_hours(item)
      return 0.to_d unless item

      evidence = item.custom_columns_data.to_h["client_change_evidence"].to_h
      regular = evidence["kind"] == "extra_hours" ? evidence["baseline_regular_hours"].to_d : item.hours_worked.to_d
      overtime = (evidence["kind"] == "extra_hours" && evidence.key?("baseline_overtime_hours")) ? evidence["baseline_overtime_hours"].to_d : item.overtime_hours.to_d
      regular + overtime + item.holiday_hours.to_d + item.pto_hours.to_d
    end

    def extra_hours_source(source, change, item, employee)
      source ||= { payroll_setup_only: true, workbook_only: true }.merge(
        employee ? PayrollImport::WageRateChoice.new(employee: employee, pay_period: @period).preview : {})
      return source unless source[:payroll_setup_only] && own_hours(item).zero?
      return source unless source[:selected_wage_rate_id].blank? || source[:wage_rate_needs_review]

      source.merge(selected_wage_rate_id: change["employee_wage_rate_id"], wage_rate_needs_review: false)
    end

    def extra_hours_period_config
      PayrollIntake::ExtraHoursPolicy.period_config(
        company: @period.company,
        start_date: @period.start_date,
        end_date: @period.end_date,
        pay_period: @period,
        session: @session
      )
    end

    # The review worked the new hours out from the person's first file row.
    # Previewing again would do the same, so say what staff can do instead.
    def refuse_other_duplicate_row!(change, row, source_rows)
      reviewed = source_rows.find { |source| source[:employee_id].to_s == change[:employee_id].to_s }
      return if reviewed.nil? || reviewed[:source_row_id] == row[:source_row_id]

      raise ArgumentError, "#{change[:employee_name]} is on two file rows, and these extra hours were worked out from the row you left out. Include that row instead, or choose “Don’t apply this change” and add the hours on the payroll worksheet."
    end

    def verify_extra_hours_baseline!(change, input, previewed_baselines)
      current_reg = BigDecimal(change[:baseline_regular_hours].to_s.presence || "0").round(2)
      current_ot = BigDecimal(change[:baseline_overtime_hours].to_s.presence || "0").round(2)

      expected = previewed_baselines["#{@submission.id}:#{change[:change_index]}"]&.stringify_keys
      expected_token = expected&.dig("preview_token").to_s
      if expected.blank? || expected_token.blank?
        raise ArgumentError, "Preview baseline is missing for #{change[:employee_name]}. Preview again before applying."
      end

      sent_token = input[:preview_token].to_s
      unless sent_token.present? && sent_token.bytesize == expected_token.bytesize &&
          ActiveSupport::SecurityUtils.secure_compare(sent_token, expected_token)
        raise ArgumentError, "This preview is out of date for #{change[:employee_name]}. Preview again before applying."
      end
      if expected["wage_rate"].present? && expected["wage_rate"].to_d != change[:wage_rate].to_d
        raise ArgumentError, "#{change[:employee_name]}'s pay rate changed after this review opened. Open the review again to see it."
      end

      if change[:saved_paycheck_fingerprint] && change[:saved_paycheck_fingerprint] != expected["saved_paycheck_fingerprint"]
        raise ArgumentError, "The saved paycheck changed for #{change[:employee_name]}. Preview again before applying."
      end

      prev_reg = BigDecimal(expected["baseline_regular_hours"].to_s.presence || "0").round(2)
      prev_ot = BigDecimal(expected["baseline_overtime_hours"].to_s.presence || "0").round(2)
      if prev_reg != current_reg || prev_ot != current_ot
        raise ArgumentError, "Worksheet hours changed for #{change[:employee_name]} since this preview was opened (preview: #{prev_reg.to_s("F")} regular / #{prev_ot.to_s("F")} overtime; current: #{current_reg.to_s("F")} regular / #{current_ot.to_s("F")} overtime). Preview again before applying."
      end

      return unless input.key?(:baseline_regular_hours) || input.key?(:baseline_overtime_hours)

      sent_reg = input.key?(:baseline_regular_hours) && input[:baseline_regular_hours].present? ? BigDecimal(input[:baseline_regular_hours].to_s).round(2) : current_reg
      sent_ot = input.key?(:baseline_overtime_hours) && input[:baseline_overtime_hours].present? ? BigDecimal(input[:baseline_overtime_hours].to_s).round(2) : current_ot
      return if sent_reg == current_reg && sent_ot == current_ot

      raise ArgumentError, "Worksheet hours changed for #{change[:employee_name]} since this preview was opened (preview: #{sent_reg.to_s("F")} regular / #{sent_ot.to_s("F")} overtime; current: #{current_reg.to_s("F")} regular / #{current_ot.to_s("F")} overtime). Preview again before applying."
    rescue ArgumentError => e
      raise e if e.message.include?("Preview again before applying.")

      raise ArgumentError, "Invalid baseline hours for #{change[:employee_name]}. Preview again before applying."
    end

    def apply_extra_hours!(row, change, input, running_state:)
      mode = change[:extra_hours_mode].to_s
      rate = change[:wage_rate]
      base_reg = running_state[:regular_hours]
      base_ot = running_state[:overtime_hours]
      job_key = "#{change[:employee_wage_rate_id]}:#{rate.to_d.to_s("F")}"
      line_state = running_state[:line_hours][job_key] || {
        regular_hours: change[:baseline_line_regular_hours].nil? ? base_reg : change[:baseline_line_regular_hours].to_d,
        overtime_hours: change[:baseline_line_overtime_hours].nil? ? base_ot : change[:baseline_line_overtime_hours].to_d
      }
      line_base_reg = line_state[:regular_hours]
      line_base_ot = line_state[:overtime_hours]
      reason = input[:reason].to_s.strip
      entry_payload = nil

      resolved = case mode
      when "straight_time"
        hours_input = input[:hours].presence || input[:regular_hours]
        outcome = PayrollIntake::ExtraHoursPolicy.resolve_deltas!(
          mode: "straight_time",
          baseline_regular: base_reg,
          baseline_overtime: base_ot,
          line_baseline_regular: line_base_reg,
          line_baseline_overtime: line_base_ot,
          rate: rate,
          hours: hours_input,
          overtime_hours: input[:overtime_hours]
        )
        if outcome[:hours] != change[:hours].to_d
          require_adjustment_reason!(change[:employee_name], reason)
        end
        entry_payload = {
          hours: PayrollIntake::ExtraHoursPolicy.format_hours(outcome[:hours]),
          regular_hours: PayrollIntake::ExtraHoursPolicy.format_hours(outcome[:delta_regular_hours]),
          overtime_hours: "0",
          hours_mode: "straight_time",
          employee_wage_rate_id: change[:employee_wage_rate_id],
          rate: rate
        }
        outcome
      when "split"
        if input[:regular_hours].to_s.strip.empty? && input[:overtime_hours].to_s.strip.empty?
          raise ArgumentError, "Split #{change[:employee_name]}'s extra hours into regular and overtime before applying."
        end

        outcome = PayrollIntake::ExtraHoursPolicy.resolve_deltas!(
          mode: "split",
          baseline_regular: base_reg,
          baseline_overtime: base_ot,
          line_baseline_regular: line_base_reg,
          line_baseline_overtime: line_base_ot,
          rate: rate,
          regular_hours: input[:regular_hours],
          overtime_hours: input[:overtime_hours]
        )
        changed = if change[:needs_classification]
          outcome[:hours] != change[:hours].to_d
        else
          outcome[:delta_regular_hours] != change[:regular_hours].to_d ||
            outcome[:delta_overtime_hours] != change[:overtime_hours].to_d
        end
        require_adjustment_reason!(change[:employee_name], reason) if changed

        entry_payload = {
          hours: PayrollIntake::ExtraHoursPolicy.format_hours(outcome[:hours]),
          regular_hours: PayrollIntake::ExtraHoursPolicy.format_hours(outcome[:delta_regular_hours]),
          overtime_hours: PayrollIntake::ExtraHoursPolicy.format_hours(outcome[:delta_overtime_hours]),
          hours_mode: "split",
          employee_wage_rate_id: change[:employee_wage_rate_id],
          rate: rate
        }
        outcome
      when "workweek"
        workweeks = Array(change[:workweeks])
        chosen_week = if workweeks.size == 1
          1
        else
          input[:workweek]
        end
        if chosen_week.blank?
          raise ArgumentError, "Choose which workweek #{change[:employee_name]}'s extra hours belong to before applying."
        end

        outcome = PayrollIntake::ExtraHoursPolicy.resolve_deltas!(
          mode: "workweek",
          baseline_regular: base_reg,
          baseline_overtime: base_ot,
          line_baseline_regular: line_base_reg,
          line_baseline_overtime: line_base_ot,
          rate: rate,
          hours: input[:hours],
          workweek: chosen_week,
          workweeks: workweeks,
          baseline_week1: running_state[:week1_hours],
          baseline_week2: running_state[:week2_hours]
        )
        changed = outcome[:hours] != change[:hours].to_d ||
          (workweeks.size > 1 && change[:workweek].present? && outcome[:workweek] != change[:workweek].to_i)
        require_adjustment_reason!(change[:employee_name], reason) if changed

        entry_payload = {
          hours: PayrollIntake::ExtraHoursPolicy.format_hours(outcome[:hours]),
          workweek: outcome[:workweek],
          workweek_start_date: outcome[:workweek_start_date],
          workweek_end_date: outcome[:workweek_end_date],
          baseline_week1_hours: running_state[:week1_hours].to_s("F"),
          baseline_week2_hours: running_state[:week2_hours].to_s("F"),
          hours_mode: "workweek",
          employee_wage_rate_id: change[:employee_wage_rate_id],
          rate: rate
        }
        outcome
      else
        raise ArgumentError, "Choose regular/overtime hours or a workweek for #{change[:employee_name]} before applying."
      end

      entry_payload[:rate_source] = change[:rate_source] if change[:rate_source]
      row[:client_extra_hours_list] ||= []
      row[:client_extra_hours_list] << entry_payload
      row[:client_extra_hours] ||= entry_payload

      running_state[:regular_hours] = resolved[:resulting_regular_hours]
      running_state[:overtime_hours] = resolved[:resulting_overtime_hours]
      if resolved[:hours_mode] == "workweek"
        running_state[:week1_hours] = resolved[:new_week1_hours]
        running_state[:week2_hours] = resolved[:new_week2_hours]
      end
      running_state[:total_hours] = (running_state[:total_hours] + resolved[:hours]).round(2)
      running_state[:total_delta_regular] = (running_state[:total_delta_regular] + resolved[:delta_regular_hours]).round(2)
      running_state[:total_delta_overtime] = (running_state[:total_delta_overtime] + resolved[:delta_overtime_hours]).round(2)
      running_state[:total_gross_delta] = (running_state[:total_gross_delta] + resolved[:gross_pay_delta]).round(2)
      running_state[:line_hours][job_key] = {
        regular_hours: (line_base_reg + resolved[:delta_regular_hours]).round(2),
        overtime_hours: (line_base_ot + resolved[:delta_overtime_hours]).round(2)
      }

      row[:missing_revel_hours_with_deductions] = false
      reviewed_value = PayrollIntake::ExtraHoursPolicy.format_hours(resolved[:hours])
      evidence = {
        hours_mode: resolved[:hours_mode],
        workweek: resolved[:workweek],
        workweek_start_date: resolved[:workweek_start_date],
        workweek_end_date: resolved[:workweek_end_date],
        regular_hours: PayrollIntake::ExtraHoursPolicy.format_hours(resolved[:delta_regular_hours]),
        overtime_hours: PayrollIntake::ExtraHoursPolicy.format_hours(resolved[:delta_overtime_hours]),
        delta_regular_hours: resolved[:delta_regular_hours].to_s("F"),
        delta_overtime_hours: resolved[:delta_overtime_hours].to_s("F"),
        resulting_regular_hours: resolved[:resulting_regular_hours].to_s("F"),
        resulting_overtime_hours: resolved[:resulting_overtime_hours].to_s("F"),
        gross_pay_delta: format("%.2f", resolved[:gross_pay_delta])
      }.compact
      { reviewed_value: reviewed_value, evidence: evidence }
    end

    def require_adjustment_reason!(employee_name, reason)
      return if reason.present? && reason.length <= 1000

      raise ArgumentError, "Enter a reason (up to 1000 characters) for changing #{employee_name}'s client entry."
    end

    def prior_items(lock_paychecks: false)
      items = @period.payroll_items.includes(:employee)
      items = items.lock if lock_paychecks
      items.select do |item|
        evidence = item.custom_columns_data.to_h["client_change_evidence"].to_h
        evidence["submission_id"].present? && evidence["submission_id"].to_s != @submission.id.to_s
      end
    end

    def pay_state(item, source)
      { saved_period_pay: (item.salary_override.to_d.to_s("F") if item&.salary_override.to_d.positive?),
        workbook_period_pay: (source[:period_pay].to_s if source && source[:period_pay].to_d.positive?) }
    end

    def apply_owner_pay!(row, change, input, value)
      pay = change.slice(:saved_period_pay, :workbook_period_pay)
      conflict = pay.values.compact.any? { |amount| amount.to_d != value.to_d }
      choice = input[:pay_choice].presence
      if conflict || choice
        unless %w[client saved workbook].include?(choice) && pay.all? { |key, amount| amount.to_d == input[key].to_d }
          raise ArgumentError, "Choose which pay to use for #{change[:employee_name]}; saved or workbook pay differs. Review the current amounts again."
        end
        if choice != "client"
          reason = input[:reason].to_s.strip
          raise ArgumentError, "Enter a reason (up to 1000 characters) for changing #{change[:employee_name]}'s client entry." unless reason.present? && reason.length <= 1000
        end
        if choice == "saved"
          item = @period.payroll_items.find_by!(employee_id: change[:employee_id])
          raise ArgumentError, "Saved pay is missing for #{change[:employee_name]}." unless pay[:saved_period_pay].to_d.positive?

          row[:period_pay] = pay[:saved_period_pay]
          row[:period_pay_evidence] = item.custom_columns_data.to_h["period_pay_evidence"].to_h.deep_symbolize_keys
          if row[:period_pay_evidence].empty?
            row.delete(:period_pay)
            row.delete(:period_pay_evidence)
          end
          return
        elsif choice == "workbook"
          raise ArgumentError, "Workbook pay is missing for #{change[:employee_name]}." unless pay[:workbook_period_pay].to_d.positive?

          return
        end
      end
      row[:period_pay] = value
      row[:period_pay_evidence] = { scope: "THIS EMPLOYEE ONLY", source: "Client revision #{@submission.revision}",
        effective_pay_date: @period.pay_date.iso8601, source_type: "client_submission", submission_id: @submission.id,
        change_index: change[:change_index], submitted_amount: change[:amount] }
    end

    # Job rates in effect on the pay period end date (M3-4).
    def active_rate(employee, row)
      return RegularPayRate.for(employee, @period.end_date) if RegularPayRate.regular?(row)

      employee&.wage_rates_on(@period.end_date)&.find { |rate| rate.id.to_s == row["employee_wage_rate_id"].to_s }
    end

    def legacy_manual_row?(row)
      return false if row["standing_change_id"]

      (row["kind"] == "owner_pay" && !row["employee_id"]) ||
        (row["kind"] == "extra_hours" && !row["employee_wage_rate_id"] && !RegularPayRate.regular?(row))
    end

    # The rate the client saw when they sent the hours, or the one a raise in
    # the same files moved it to.
    def expected_rate?(row, rate)
      return true if rate.rate == row["wage_rate"].to_d

      @raises ||= Raises.new(period: @submission.period, submission: @submission)
      @raises.explains_rate?(row, rate.rate)
    end

    def availability_error(row, employee, rate = nil)
      if row["standing_change_id"]
        field = PayrollStandingChange.find_by(id: row["standing_change_id"], company_id: @period.company_id)
        unless field&.active? && field.employee_id == row["employee_id"] && field.kind == row["kind"] && field.employee_wage_rate_id == row["employee_wage_rate_id"]
          return "Configured entry changed. Resolve this client change before applying."
        end
      end
      return "The employee for this client change is missing or belongs to another company." unless employee
      return "#{employee.full_name} is #{employee.status}. Resolve this client change before applying." unless employee.active?
      unless Employee.where(id: employee.id).eligible_for_period(@period.start_date, @period.end_date).exists?
        return "#{employee.full_name} is not eligible for this pay period. Resolve this client change before applying."
      end
      if @period.pay_period_excluded_employees.exists?(employee_id: employee.id) && !(row["kind"] == "owner_pay" && managed_owner_exclusion(employee.id))
        return "#{employee.full_name} is excluded from this pay period. Resolve this client change before applying."
      end
      return "#{employee.full_name} no longer uses variable salary." if row["kind"] == "owner_pay" && !employee.payroll_compensation_on(@period.end_date).variable_salary?
      if row["kind"] == "extra_hours"
        if RegularPayRate.regular?(row)
          return RegularPayRate.refusal(employee, @period.end_date) ||
            ("#{employee.full_name}'s regular pay rate changed. Ask the client to check the new rate and send the hours again." unless expected_rate?(row, rate))
        end
        unless employee.payroll_compensation_on(@period.end_date).hourly_pay_basis? && rate && rate.rate && expected_rate?(row, rate)
          return "Saved job and rate are missing, inactive or changed for #{employee.full_name}. Resolve this client change before applying."
        end
      end
      nil
    end
  end
end
