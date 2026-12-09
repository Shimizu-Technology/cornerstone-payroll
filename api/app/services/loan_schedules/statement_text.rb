# frozen_string_literal: true

module LoanSchedules
  # Builds plain-language stub notes from frozen PayrollItemLoanScheduleLine rows
  # (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §7). Notes render whenever frozen
  # lines exist, regardless of whether the company switch is currently on, so
  # posted stubs and reprints stay stable.
  class StatementText
    Result = Data.define(:row_notes, :statement_only_notes, :statement_notes, :compact_row_notes, :compact_statement_notes) do
      def any?
        statement_notes.any?
      end

      def notes_for_row(row)
        row_notes.fetch(row, [])
      end

      def compact_notes_for_row(row)
        compact_row_notes.fetch(row, [])
      end

      def fingerprint_facts
        statement_notes.map do |note|
          [ note[:kind], note[:deduction_label], note[:loan_name], note[:lines] ]
        end
      end
    end

    class << self
      # Returns nil when the paycheck has no frozen loan_schedule_lines at all,
      # so callers can omit :loan_notes completely for every-payday / switch-off stubs.
      def for_payroll_item(payroll_item, breakdown:)
        lines = load_lines(payroll_item)
        return nil if lines.empty?

        lines_by_loan_id = lines.index_by(&:employee_loan_id)
        matched_loan_ids = Set.new
        row_notes = {}
        compact_row_notes = {}
        statement_notes = []

        breakdown.deductions.each do |row|
          loan_ids = breakdown.deduction_loan_ids(row)
          next if loan_ids.empty?

          # A loan's notes go under the first row that reports it, once.
          row_lines = loan_ids.filter_map { |loan_id| lines_by_loan_id[loan_id] }
            .reject { |line| matched_loan_ids.include?(line.employee_loan_id) }
          next if row_lines.empty?

          prefix = loan_ids.size > 1
          deduction_label = PayrollLabels.deduction(row)
          full_for_row = []
          compact_for_row = []

          row_lines.each do |line|
            matched_loan_ids << line.employee_loan_id
            texts = for_line(line, prefix_loan_name: prefix)
            next if texts.empty?

            full_for_row.concat(texts)
            compact_for_row.concat(compact_for_line(line, prefix_loan_name: prefix))
            statement_notes << {
              employee_loan_id: line.employee_loan_id,
              loan_name: line.employee_loan.name,
              deduction_label: deduction_label,
              kind: "deduction",
              lines: texts
            }
          end

          row_notes[row] = full_for_row if full_for_row.any?
          compact_row_notes[row] = compact_for_row if compact_for_row.any?
        end

        statement_only_notes = []
        compact_statement_notes = []

        lines.reject { |line| matched_loan_ids.include?(line.employee_loan_id) }
          .sort_by { |line| [ line.employee_loan.name.to_s.downcase, line.id ] }
          .each do |line|
            texts = for_unmatched_line(line)
            next if texts.empty?

            note = {
              employee_loan_id: line.employee_loan_id,
              loan_name: line.employee_loan.name,
              deduction_label: nil,
              kind: "statement",
              lines: texts
            }
            statement_only_notes << note
            statement_notes << note
            compact_statement_notes.concat(compact_for_unmatched_line(line))
          end

        Result.new(
          row_notes: row_notes,
          statement_only_notes: statement_only_notes,
          statement_notes: statement_notes,
          compact_row_notes: compact_row_notes,
          compact_statement_notes: compact_statement_notes
        )
      end

      def for_line(line, prefix_loan_name: false)
        target = line.target.to_d
        taken = line.taken.to_d
        return [] unless target.positive?

        if taken.zero?
          return [] if line.slot_status == "collect_only"

          return [ skipped_sentence(line) ]
        end

        notes = []

        if line.slot_status == "collect_only"
          origin_text = format_origin_dates(line.carried_from)
          notes << if origin_text
            "Carried amount from #{origin_text} collected on this payroll"
          else
            "Carried amount collected on this payroll"
          end
        else
          if line.carried_in.to_d.positive?
            origin_text = format_origin_dates(line.carried_from)
            notes << if origin_text
              "Includes #{money(line.carried_in)} carried from #{origin_text}"
            else
              "Includes #{money(line.carried_in)} carried from earlier paydays"
            end
          end

          covered_missed_entries(line).each do |entry|
            notes << missed_month_sentence(entry)
          end
        end

        if taken < target
          short = (target - taken).round(2)
          notes << "#{money(taken)} of #{money(target)} taken; #{money(short)} carries to your next scheduled payday"
        elsif line.balance_capped?
          notes << "Final payment; loan paid off"
        end

        prefix_loan_name ? notes.map { |text| "#{line.employee_loan.name}: #{text}" } : notes
      end

      def compact_for_line(line, prefix_loan_name: false)
        target = line.target.to_d
        taken = line.taken.to_d
        return [] unless target.positive?

        if taken.zero?
          return [] if line.slot_status == "collect_only"

          text = prefix_loan_name ? "#{line.employee_loan.name}: not taken, carries" : "not taken, carries"
          return [ text ]
        end

        notes = []
        if line.slot_status == "collect_only"
          notes << "incl. #{money(line.carried_in)} carried" if line.carried_in.to_d.positive?
        else
          notes << "incl. #{money(line.carried_in)} carried" if line.carried_in.to_d.positive?
          notes << "incl. #{money(line.missed_amount)} prior mo." if line.missed_amount.to_d.positive?
        end

        if taken < target
          short = (target - taken).round(2)
          notes << "#{money(short)} short, carries"
        elsif line.balance_capped?
          notes << "final payment"
        end

        prefix_loan_name ? notes.map { |text| "#{line.employee_loan.name}: #{text}" } : notes
      end

      def format_origin_dates(carried_from)
        dates = Array(carried_from).filter_map do |entry|
          raw = entry.is_a?(Hash) ? (entry["pay_date"] || entry[:pay_date]) : nil
          parse_date(raw)
        end.uniq.sort

        return nil if dates.empty?
        return format_full_date(dates.first) if dates.one?

        if dates.size > 3
          return "#{format_full_date(dates.last)} and #{dates.size - 1} earlier paydays"
        end

        formatted = dates.each_with_index.map do |date, idx|
          next_date = dates[idx + 1]
          if next_date && next_date.year == date.year
            date.strftime("%b %-d")
          else
            format_full_date(date)
          end
        end

        return "#{formatted[0]} and #{formatted[1]}" if formatted.size == 2

        "#{formatted[0..-2].join(', ')} and #{formatted.last}"
      end

      private

      def load_lines(payroll_item)
        if payroll_item.association(:loan_schedule_lines).loaded?
          lines = payroll_item.loan_schedule_lines.to_a
          if lines.any? && lines.any? { |line| !line.association(:employee_loan).loaded? }
            ActiveRecord::Associations::Preloader.new(records: lines, associations: :employee_loan).call
          end
          lines
        elsif !payroll_item.persisted?
          []
        else
          payroll_item.loan_schedule_lines.includes(:employee_loan).to_a
        end
      end

      def for_unmatched_line(line)
        target = line.target.to_d
        taken = line.taken.to_d
        return [] unless target.positive?

        if taken.zero?
          return [] if line.slot_status == "collect_only"

          [ skipped_sentence(line) ]
        else
          for_line(line, prefix_loan_name: true)
        end
      end

      def compact_for_unmatched_line(line)
        target = line.target.to_d
        taken = line.taken.to_d
        return [] unless target.positive?

        if taken.zero?
          return [] if line.slot_status == "collect_only"

          [ "#{line.employee_loan.name}: not taken, carries" ]
        else
          compact_for_line(line, prefix_loan_name: true)
        end
      end

      def skipped_sentence(line)
        "#{line.employee_loan.name}: #{money(line.target)} scheduled for this payday was not taken and carries to your next scheduled payday."
      end

      def covered_missed_entries(line)
        Array(line.missed).select do |entry|
          next false unless entry.is_a?(Hash)

          covered = entry.key?("covered") ? entry["covered"] : entry[:covered]
          amount = (entry["amount"] || entry[:amount]).to_d
          covered == true && amount.positive?
        end.sort_by { |entry| (entry["month"] || entry[:month]).to_s }
      end

      def missed_month_sentence(entry)
        amount = (entry["amount"] || entry[:amount]).to_d
        month_date = parse_date(entry["month"] || entry[:month])
        slot_date = parse_date(entry["slot_pay_date"] || entry[:slot_pay_date])
        month_label = month_date ? month_date.strftime("%B %Y") : (entry["month"] || entry[:month]).to_s
        if slot_date
          "Includes #{money(amount)} for #{month_label}, not taken on #{format_full_date(slot_date)}"
        else
          "Includes #{money(amount)} for #{month_label}"
        end
      end

      def parse_date(value)
        return value if value.is_a?(Date)
        return nil if value.blank?

        Date.iso8601(value.to_s)
      rescue ArgumentError
        Date.parse(value.to_s)
      rescue ArgumentError
        nil
      end

      def format_full_date(date)
        date.strftime("%b %-d, %Y")
      end

      def money(amount)
        MoneyText.currency(amount)
      end
    end
  end
end
