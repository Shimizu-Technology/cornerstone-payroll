# frozen_string_literal: true

module Books
  # The entries nobody has signed yet, oldest first, for "what's next" after
  # signing. It reads dates, not amounts: one here may still not be bookable, so
  # the page checks an entry's own status before it offers it. An entry that was
  # signed before payroll changed isn't here, because finding one means reading
  # every signed payroll again. The list of paydays shows those.
  module UnsignedEntries
    LIMIT = 20

    module_function

    def call(company:)
      periods = PayPeriod.committed.where(company: company, parallel_run: false).where.not(committed_at: nil)
      paydays = PaydayList.rows(periods).index_by { |row| row[:id] }.except(*imported(company))
      signed = BooksSignedEntry.where(company_id: company.id).standing.pluck(:pay_period_id, :kind, :source_id).to_set
      entries = paydays.values.map { |row| [ row[:id], "payday", row[:id], row[:pay_date] ] } + reversals(company, periods)
      waiting = entries.select { |id, kind, source_id, _| paydays.key?(id) && signed.exclude?([ id, kind, source_id ]) }
        .sort_by { |id, kind, source_id, date| [ date, kind == "payday" ? 0 : 1, id, source_id ] }
      { entries: waiting.first(LIMIT).map { |id, kind, source_id, date| { payday: paydays.fetch(id), kind: kind, source_id: source_id, date: date } } }
    end

    # Dated as PayrollJournal::Events dates them: the Guam day of the void.
    def reversals(company, periods)
      postings = PayrollLiabilityPosting.where(company_id: company.id, pay_period_id: periods.select(:id))
      paychecks = postings.where(posting_type: "paycheck_reversal").pluck(:id, :pay_period_id, Arel.sql("metadata ->> 'payroll_item_id'"))
      reversed_at = PayrollItem.where(company_id: company.id, id: paychecks.map(&:last)).pluck(:id, :payroll_reversed_at).to_h
      voids = postings.joins(:pay_period).where(source_posting_id: postings.where(posting_type: "commit").select(:id))
        .where.not(posting_type: "paycheck_reversal").where.not(pay_periods: { voided_at: nil }).pluck(:id, :pay_period_id, "pay_periods.voided_at")
      paychecks.filter_map { |id, period_id, item_id| [ period_id, "paycheck_reversal", id, reversed_at[item_id.to_i] ] if reversed_at[item_id.to_i] }
        .concat(voids.map { |id, period_id, at| [ period_id, "payroll_void", id, at ] })
        .map { |period_id, kind, id, at| [ period_id, kind, id, PayrollBusinessClock.date_for(at) ] }
    end

    # History from another payroll company never makes an entry.
    def imported(company)
      PriorProviderHistoryOnboarding.where(company_id: company.id).pluck(Arel.sql("evidence -> 'source_run_ids'")).flatten.compact.map(&:to_i)
    end
  end
end
