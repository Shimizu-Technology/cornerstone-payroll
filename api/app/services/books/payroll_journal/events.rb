# frozen_string_literal: true

module Books
  class PayrollJournal
    class Events
      def initialize(period, loan_payments)
        @period = period
        @loan_payments = loan_payments
        @items = period.payroll_items.sort_by(&:id)
        @postings = period.payroll_liability_postings.to_a
      end

      def journals
        original, other_postings = original_posting
        entries = original.entries.group_by(&:payroll_item_id)
        lines_by_item = @items.to_h do |item|
          [ item.id, Paycheck.new(item, @period.pay_date, entries.fetch(item.id, []), @loan_payments.fetch(item.id, [])).lines ]
        end

        [ journal(:payday, @period.pay_date, @period.id, lines_by_item.values.flatten),
          *reversal_journals(original, other_postings, lines_by_item) ]
      end

      private

      def original_posting
        originals, others = @postings.partition { |posting| posting.posting_type == "commit" }
        original = originals.first
        item_ids = @items.map(&:id).to_set
        unless originals.one? && original.liability_date == @period.pay_date &&
            @postings.all? { |posting| posting.company_id == @period.company_id &&
              posting.entries.all? { |entry| entry.company_id == @period.company_id && item_ids.include?(entry.payroll_item_id) } }
          raise Refusal, "The original payroll liability posting is missing or cannot be verified."
        end
        [ original, others ]
      end

      def reversal_journals(original, postings, lines_by_item)
        paycheck_postings, void_postings = postings.partition { |posting| posting.posting_type == "paycheck_reversal" }
        reversed_items, active_items = @items.partition(&:payroll_reversed_at?)
        by_item = paycheck_postings.group_by { |posting| posting.metadata["payroll_item_id"] }
        unless by_item.keys.to_set == reversed_items.map(&:id).to_set
          raise Refusal, "Paycheck reversal evidence is missing or inconsistent."
        end

        original_entries = original.entries.group_by(&:payroll_item_id)
        reversals = reversed_items.map do |item|
          matches = by_item.fetch(item.id)
          unless matches.one? && inverse?(matches.first.entries, original_entries.fetch(item.id, []))
            raise Refusal, "The paycheck reversal does not match the original liability posting."
          end

          reverse(:paycheck_reversal, item.payroll_reversed_at, matches.first, lines_by_item.fetch(item.id))
        end

        if @period.voided?
          source_postings = [ original, *paycheck_postings ]
          by_source = void_postings.group_by(&:source_posting_id)
          unless @period.voided_at && void_postings.size == source_postings.size && source_postings.all? { |source|
              matches = by_source.fetch(source.id, [])
              matches.one? && matches.first.reversal? && inverse?(matches.first.entries, source.entries)
            }
            raise Refusal, "The payroll void does not match the original liability postings."
          end
          lines = active_items.flat_map { |item| lines_by_item.fetch(item.id) }
          reversals << reverse(:payroll_void, @period.voided_at, by_source.fetch(original.id).first, lines) if lines.any?
        elsif void_postings.any?
          raise Refusal, "This payroll has a liability change that cannot be tied to a saved reversal."
        end

        reversals.sort_by { |entry| [ entry.date, entry.source_id ] }
      end

      def inverse?(reversing, originals)
        amounts(reversing) == amounts(originals).transform_values(&:-@)
      end

      def amounts(entries)
        entries.to_h do |entry|
          [ [ entry.payroll_item_id, entry.component_key, entry.category, entry.authority ], entry.amount ]
        end
      end

      def reverse(kind, time, posting, lines)
        date = PayrollBusinessClock.date_for(time)
        journal(kind, date, posting.id, lines.map do |line|
          line.with(date: date, side: line.side == :debit ? :credit : :debit,
            source_ids: line.source_ids.merge(reversal_posting_id: posting.id))
        end)
      end

      def journal(kind, date, source_id, lines)
        debits, credits = lines.partition { |line| line.side == :debit }
        debit_cents = debits.sum(&:amount_cents)
        credit_cents = credits.sum(&:amount_cents)
        raise Refusal, "The journal does not balance to the cent." unless debit_cents == credit_cents

        Journal.new(kind: kind, date: date, source_id: source_id, lines: lines,
          debit_cents: debit_cents, credit_cents: credit_cents)
      end
    end
  end
end
