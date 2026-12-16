# frozen_string_literal: true

module ClientProfitability
  # Hours, cost, fees and margin per Payroll client for whole months.
  #
  # Cost: each practice-company employee's payroll cost for paychecks whose pay
  # date falls in the period, taken from AnnualPayrollSummary#
  # payroll_cost_by_employee so the total always equals that report's "total
  # payroll cost" for the same client and dates. It is split across the
  # clients that person logged hours to in the period, in proportion to
  # approved hours (clock hours count as approved). Pending hours are shown
  # and only costed when cost_pending is on.
  #
  # Fees: InvoiceServiceFeeRevenue for the same service months.
  #
  # Across the time change (p2.07), once the practice company uses Payroll's
  # own time (TimeAuthority#active?), Payroll work lines and time-only
  # contributions join Tax's rows. Each person and date counts from one
  # source only, by switch date; whatever can't count is listed as
  # unresolved, never added to a total. With the switch off and no Payroll
  # time, the report is exactly what it was before.
  #
  # Once the organization's Tax Practice timekeeping master is on (p4.05,
  # TaxPracticeNativeMaster), hours match client and staff links by native
  # Tax IDs (LinkResolver), unlinked hours of one native client share a line,
  # and category and task details use the native service names. Staff the
  # crosswalk didn't bind keep matching by their legacy Tax user ID, so their
  # hours, cost and attribution are unchanged. With it off, nothing here
  # changes.
  #
  # See docs/CLIENT_PROFITABILITY.md for the rules and their limits.
  class Report
    ZERO = BigDecimal("0")

    Bucket = Struct.new(:key, :kind, :company_id, :invoice_recipient_id, :tax_client_id, :native_tax_client_id, :name, keyword_init: true)
    # A Tax hours row counted as the person whose staff link it matched by
    # native user (LinkResolver#staff_link).
    class StaffKeyedRow < SimpleDelegator
      attr_reader :tax_user_id

      def initialize(row, tax_user_id)
        super(row)
        @tax_user_id = tax_user_id
      end
    end
    # Lines that are a billed client: a Payroll client, or an invoice
    # customer with no Payroll client that a Tax client is linked to.
    CLIENT_KINDS = %w[company recipient].freeze
    # Hours with no billed client, in display order. time_only only exists
    # once Payroll's own time is in use.
    UNASSIGNED_KINDS = %w[unlinked_client no_client time_only].freeze
    SOURCES = %w[legacy native time_only].freeze
    # Why hours were left out of every total (p2.07).
    UNRESOLVED_REASONS = {
      "tax_after_switch" => "Tax hours dated on or after this person's switch to Payroll time",
      "payroll_before_switch" => "Payroll hours dated before this person's switch to Payroll time",
      "review_not_approved" => "Payroll hours whose clock session review was denied or needs correction",
      "split_total_changed" => "Payroll clock sessions whose worked time changed after they were split"
    }.freeze

    attr_reader :period

    # cost_basis: "pay_date" or "work_period"; nil uses the saved setting.
    def initialize(organization:, period:, settings: ClientProfitabilitySetting.for(organization), cost_pending: false, spread_overhead: false,
                   cost_basis: nil)
      if cost_basis && !ClientProfitabilitySetting::COST_BASES.include?(cost_basis)
        raise ReportValidationError, "Count pay by must be pay date or work period"
      end

      @requested_cost_basis = cost_basis
      @organization = organization
      @period = period
      @settings = settings
      @cost_pending = cost_pending
      @spread_overhead = spread_overhead
    end

    def call
      @rows = WorkHourRow.where(organization_id: @organization.id, work_date: @period.range).to_a
      @practice_company = @settings.effective_practice_company
      @native_ids = TaxPracticeNativeMaster.enabled?(@organization)
      # Only active links, and only to records that still belong here (a
      # company can be transferred to another organization).
      # Links to an invoice customer count only for customers in the book the
      # report reads fees from; any other is treated as not linked.
      client_links = WorkHourClientLink.reportable(@organization, finance_book).includes(:invoice_recipient).to_a
      @client_links = client_links.index_by(&:tax_client_id)
      staff_links = WorkHourStaffLink.active.where(organization_id: @organization.id).includes(:employee)
                                     .select { |link| link.disposition == "no_payroll" || link.employee&.company_id == @practice_company&.id }
      @staff_links = staff_links.index_by(&:tax_user_id)
      @links = LinkResolver.new(client_links: client_links, staff_links: staff_links, native: @native_ids)
      @rows = keyed_by_staff_link(@rows) if @native_ids
      @counted_rows = @rows
      reconcile_time_sources! if transition?

      buckets = {}
      hours = Hash.new { |hash, key| hash[key] = new_hours }
      @counted_rows.each do |row|
        bucket = bucket_for(row)
        buckets[bucket.key] ||= bucket
        buckets[bucket.key].tax_client_id ||= bucket.tax_client_id
        add_hours(hours[[ bucket.key, row.tax_user_id ]], row)
      end

      costs = allocate_costs(hours)
      fees = fee_rows
      fees.each_key do |key|
        next if key.nil? || buckets.key?(key)

        kind, id = key.split(":")
        buckets[key] = kind == "company" ? Bucket.new(key: key, kind: "company", company_id: id.to_i) : Bucket.new(key: key, kind: "recipient", invoice_recipient_id: id.to_i)
      end
      name_clients(buckets.values)

      lines = buckets.values.map { |bucket| line_for(bucket, hours, costs, fees) }
      overhead_spread = spread_overhead!(lines)

      clients = lines.select { |line| CLIENT_KINDS.include?(line[:kind]) }.sort_by { |line| line[:name].downcase }
      overhead = lines.find { |line| line[:kind] == "overhead" }
      unassigned = lines.select { |line| UNASSIGNED_KINDS.include?(line[:kind]) }
                        .sort_by { |line| [ UNASSIGNED_KINDS.index(line[:kind]).clamp(0, 2), line[:name].downcase ] }
      unlinked_fees = fees[nil] || { amount: ZERO, tax_prep_amount: ZERO }
      unallocated = @unallocated_costs

      result = {
        period: @period.as_json,
        options: { cost_pending: @cost_pending, spread_overhead: @spread_overhead, cost_basis: cost_basis },
        cost_basis: cost_basis_summary,
        practice_company: @practice_company && { id: @practice_company.id, name: @practice_company.name },
        finance_book: finance_book && { id: finance_book.id, name: finance_book.name },
        coverage: coverage,
        clients: clients.map { |line| present(line) },
        overhead: overhead && present(overhead).merge(spread: overhead_spread),
        unassigned: unassigned.map { |line| present(line) },
        unlinked_fees: { fees: money(unlinked_fees[:amount]), tax_prep_fees: money(unlinked_fees[:tax_prep_amount]) },
        unallocated_costs: unallocated.map { |entry| entry.merge(cost: money(entry[:cost])) },
        # Shown for reference only: the Annual Payroll Summary leaves these
        # imported paychecks out, so they are not in any total or allocation.
        imported_pay_not_linked: { paycheck_count: @excluded_unlinked[:paycheck_count], cost: money(@excluded_unlinked[:total_payroll_cost]) },
        staff: staff_summary(hours),
        totals: totals(lines, unlinked_fees, unallocated)
      }
      return result unless transition?

      result[:totals][:unresolved_hours] = hours_string(@unresolved.sum(ZERO) { |item| item[:hours] })
      result.merge(time_sources: time_sources_summary(hours))
    end

    private

    def finance_book
      @finance_book ||= @settings.effective_finance_book
    end

    def new_hours
      tally = ->(hash, key) { hash[key] = { approved: ZERO, pending: ZERO } }
      { counted: ZERO, approved: ZERO, pending: ZERO, detail: Hash.new(&tally), sources: Hash.new(&tally), periods: Hash.new(&tally) }
    end

    def add_hours(entry, row)
      kind = row.pending? ? :pending : :approved
      entry[kind] += row.hours.to_d
      entry[:counted] += row.hours.to_d if kind == :approved || @cost_pending
      entry[:detail][detail_key(row)][kind] += row.hours.to_d
      return unless transition?

      entry[:sources][source_of(row)][kind] += row.hours.to_d
      entry[:periods][service_period_of(row)][kind] += row.hours.to_d
    end

    def bucket_for(row)
      return Bucket.new(key: "time_only", kind: "time_only", name: "Time-only contributions (no client)") if time_only?(row)
      return Bucket.new(key: "no_client", kind: "no_client", name: transition? ? "No client chosen" : "No client chosen in Tax") if row.unassigned

      link = @links.client_link(row.tax_client_id, row.native_tax_client_id)
      if link&.disposition == "company"
        Bucket.new(key: "company:#{link.company_id}", kind: "company", company_id: link.company_id)
      elsif link&.disposition == "recipient"
        recipient_bucket(link)
      elsif link&.disposition == "internal" || row.internal?
        Bucket.new(key: "overhead", kind: "overhead", name: "Internal / overhead")
      else
        unlinked_bucket(row)
      end
    end

    # Hours for a Tax client no link covers. Once native IDs are read, rows
    # of one native client share a line whatever legacy ID they came with; a
    # Payroll work line recorded against the native records has no legacy ID.
    def unlinked_bucket(row)
      native_id = row.native_tax_client_id if @native_ids || row.tax_client_id.nil?
      if native_id
        Bucket.new(key: "native_tax_client:#{native_id}", kind: "unlinked_client", tax_client_id: row.tax_client_id,
                   native_tax_client_id: native_id, name: row.client_name)
      else
        Bucket.new(key: "tax_client:#{row.tax_client_id}", kind: "unlinked_client", tax_client_id: row.tax_client_id,
                   name: row.client_name)
      end
    end

    def detail_key(row)
      return [ row.category || "No category", row.task ] unless @native_ids

      [ native_service_names[[ "category", row.native_category_id ]] || row.category || "No category",
        native_service_names[[ "task", row.native_task_id ]] || row.task ]
    end

    # { [kind, native ID] => name } for the native service types and tasks
    # the practice company's choices mirror.
    def native_service_names
      @native_service_names ||= if @practice_company
        TimekeepingPracticeChoice.where(company_id: @practice_company.id, source_instance: TaxPracticeNativeMaster::CHOICE_SOURCE,
                                        kind: %w[category task]).pluck(:kind, :source_id, :name)
                                 .to_h { |kind, source_id, name| [ [ kind, source_id ], name ] }
      else
        {}
      end
    end

    # A Tax login with no staff link of its own counts as the person its
    # native user is linked as; every other row keeps its own Tax user ID.
    def keyed_by_staff_link(rows)
      rows.map do |row|
        link = @links.staff_link(row.tax_user_id, row.native_user_id)
        link.nil? || link.tax_user_id == row.tax_user_id ? row : StaffKeyedRow.new(row, link.tax_user_id)
      end
    end

    def name_clients(buckets)
      company_names = Company.where(id: buckets.filter_map(&:company_id)).pluck(:id, :name).to_h
      recipient_names = InvoiceRecipient.payroll_visible.where(id: buckets.filter_map(&:invoice_recipient_id)).pluck(:id, :name).to_h
      buckets.each do |bucket|
        bucket.name = company_names[bucket.company_id] || "Client ##{bucket.company_id}" if bucket.kind == "company"
        bucket.name = recipient_names[bucket.invoice_recipient_id] || "Customer ##{bucket.invoice_recipient_id}" if bucket.kind == "recipient"
      end
    end

    # Employee payroll cost for the period, keyed by employee id (nil for
    # imported adjustments whose paycheck has no employee).
    def employee_costs
      @employee_costs ||= begin
        @excluded_unlinked = { paycheck_count: 0, total_payroll_cost: ZERO }
        @pay_date_total = ZERO
        if @practice_company
          summary = AnnualPayrollSummary.new(company: @practice_company)
          result = nil
          # Both totals come from one snapshot, so the difference shown next
          # to the Annual Payroll Summary can't straddle a payroll change made
          # between the two reads (same pattern as the cloners).
          options = ApplicationRecord.connection.transaction_open? ? {} : { isolation: :repeatable_read }
          ApplicationRecord.transaction(**options) do
            result = summary.payroll_cost_by_employee(reporting_period, basis: cost_basis)
            @pay_date_total = if cost_basis == "pay_date"
              result[:total_payroll_cost]
            else
              summary.payroll_cost_by_employee(reporting_period)[:total_payroll_cost]
            end
          end
          @excluded_unlinked = result[:excluded_unlinked]
          result[:by_employee]
        else
          {}
        end
      end
    end

    def reporting_period
      PayrollReportingPeriod.new(start_date: @period.start_date, end_date: @period.end_date)
    end

    def cost_basis
      @requested_cost_basis || @settings.cost_basis.presence || "pay_date"
    end

    # How pay was dated, and how this total compares with the Annual Payroll
    # Summary's total payroll cost for paychecks paid in the same months.
    def cost_basis_summary
      reported = employee_costs.values.sum(ZERO) { |cost| cost[:total] }
      {
        basis: cost_basis,
        cost: money(reported),
        annual_payroll_summary_cost: money(@pay_date_total),
        difference: money(reported - @pay_date_total)
      }
    end

    # Returns { [bucket_key, tax_user_id] => cost } and records costs that
    # could not be placed on any hours.
    def allocate_costs(hours)
      @unallocated_costs = []
      allocated = Hash.new(ZERO)
      tax_users_by_employee = Hash.new { |hash, key| hash[key] = [] }
      @staff_links.each_value do |link|
        tax_users_by_employee[link.employee_id] << link.tax_user_id if link.disposition == "employee"
      end
      # Payroll hours of an employee with no Tax identity are their own.
      (@native_employee_keys || {}).each { |employee_id, key| tax_users_by_employee[employee_id] << key }

      employee_costs.each do |employee_id, cost|
        next if cost[:total].zero?

        if employee_id.nil?
          @unallocated_costs << { employee_id: nil, name: "Adjustments to imported pay not linked to an employee",
                                  reason: "unlinked_adjustments", cost: cost[:total] }
          next
        end

        tax_user_ids = tax_users_by_employee[employee_id]
        weights = hours.select { |(_bucket, tax_user_id), _entry| tax_user_ids.include?(tax_user_id) }
                       .transform_values { |entry| entry[:counted] }
        parts = Allocation.split(cost[:total], weights)
        if parts.empty?
          reason = tax_user_ids.empty? ? "not_linked" : "no_hours"
          @unallocated_costs << { employee_id: employee_id, name: employee_name(employee_id), reason: reason, cost: cost[:total] }
        else
          parts.each { |key, amount| allocated[key] += amount }
        end
      end
      allocated
    end

    def employee_name(employee_id)
      @employee_names ||= Employee.where(id: employee_costs.keys.compact).to_h { |employee| [ employee.id, employee.full_name ] }
      @employee_names[employee_id] || "Employee ##{employee_id}"
    end

    # A link to an invoice customer is that customer's row, unless the
    # customer has since been given a Payroll client: then it counts as that
    # client, like a company link would.
    def recipient_bucket(link)
      company_id = recipient_company_id(link.invoice_recipient)
      if company_id
        Bucket.new(key: "company:#{company_id}", kind: "company", company_id: company_id)
      else
        Bucket.new(key: "recipient:#{link.invoice_recipient_id}", kind: "recipient", invoice_recipient_id: link.invoice_recipient_id)
      end
    end

    # Only live clients carry payroll cost, mappings or fees. A stored link or
    # setting that points at a demo or practice copy is ignored at read time.
    def eligible_companies
      Company.where(organization_id: @organization.id).live_payroll
    end

    def recipient_company_id(recipient)
      company_id = recipient&.company_id
      company_id if company_id && eligible_companies.where(id: company_id).exists?
    end

    # Fees keyed by report line. Every invoice lands on exactly one key:
    # - linked to a Payroll client: "company:ID";
    # - no Payroll client, and its customer has an explicit link here: that
    #   link's line ("recipient:ID", or "company:ID" once the customer has a
    #   Payroll client);
    # - no Payroll client, its customer has since been given one, and a Tax
    #   client is linked to that Payroll client: "company:ID" (so earlier
    #   company-less invoices follow the customer when its link is moved);
    # - otherwise nil ("Fees not linked to a client"). Nothing is inferred
    #   from names.
    def fee_rows
      return {} unless finance_book

      recipient_keys = @client_links.values.select { |link| link.disposition == "recipient" }
                                    .to_h { |link| [ link.invoice_recipient_id, recipient_bucket(link).key ] }
      linked_companies = @client_links.values.filter_map { |link| link.company_id if link.disposition == "company" }.to_set
      # Fees billed to a non-live company, directly or through a stale
      # customer link, are dropped before grouping (live_clients_only).
      rows = InvoiceServiceFeeRevenue.call(finance_book: finance_book, service_month_from: @period.start_date,
                                           service_month_through: @period.end_date,
                                           tax_prep_service_names: @settings.tax_prep_service_names, by_recipient: true,
                                           live_clients_only: true)
      recipient_companies = InvoiceRecipient.payroll_visible.where(id: rows.filter_map { |row| row[:invoice_recipient_id] }).pluck(:id, :company_id).to_h
      rows.each_with_object({}) do |row, totals|
        key = if row[:company_id]
          "company:#{row[:company_id]}"
        elsif recipient_keys.key?(row[:invoice_recipient_id])
          recipient_keys[row[:invoice_recipient_id]]
        elsif (company_id = recipient_companies[row[:invoice_recipient_id]]) && linked_companies.include?(company_id)
          "company:#{company_id}"
        end
        entry = totals[key] ||= { amount: ZERO, tax_prep_amount: ZERO }
        entry[:amount] += row[:amount]
        entry[:tax_prep_amount] += row[:tax_prep_amount].to_d
      end
    end

    def line_for(bucket, hours, costs, fees)
      people = hours.select { |(bucket_key, _tax_user_id), _entry| bucket_key == bucket.key }.map do |(_bucket_key, tax_user_id), entry|
        person = {
          tax_user_id: tax_user_id,
          name: person_name(tax_user_id),
          linked: @staff_links.key?(tax_user_id),
          hours: entry[:counted],
          approved_hours: entry[:approved],
          pending_hours: entry[:pending],
          cost: costs[[ bucket.key, tax_user_id ]],
          categories: entry[:detail].map do |(category, task), detail|
            { category: category, task: task, hours: hours_string(detail[:approved]), pending_hours: hours_string(detail[:pending]) }
          end.sort_by { |detail| [ -(detail[:hours].to_d + detail[:pending_hours].to_d), detail[:category].to_s, detail[:task].to_s ] }
        }
        transition? ? native_person_fields(person, tax_user_id, entry) : person
      end.sort_by { |person| [ -person[:hours], person[:name].downcase ] }
      fee = CLIENT_KINDS.include?(bucket.kind) ? fees[bucket.key] : nil

      {
        key: bucket.key,
        kind: bucket.kind,
        company_id: bucket.company_id,
        invoice_recipient_id: bucket.invoice_recipient_id,
        tax_client_id: bucket.tax_client_id,
        native_tax_client_id: bucket.native_tax_client_id,
        name: bucket.name,
        hours: people.sum(ZERO) { |person| person[:hours] },
        pending_hours: people.sum(ZERO) { |person| person[:pending_hours] },
        direct_cost: people.sum(ZERO) { |person| person[:cost] },
        overhead_cost: ZERO,
        fees: fee ? fee[:amount] : ZERO,
        tax_prep_fees: fee ? fee[:tax_prep_amount] : ZERO,
        people: people,
        periods: transition? ? merged_periods(hours, bucket.key) : nil
      }
    end

    # Moves overhead cost onto clients in proportion to their counted hours.
    def spread_overhead!(lines)
      overhead = lines.find { |line| line[:kind] == "overhead" }
      return false unless @spread_overhead && overhead && overhead[:direct_cost].nonzero?

      clients = lines.select { |line| CLIENT_KINDS.include?(line[:kind]) }
      parts = Allocation.split(overhead[:direct_cost], clients.to_h { |line| [ line[:key], line[:hours] ] })
      return false if parts.empty?

      clients.each { |line| line[:overhead_cost] = parts.fetch(line[:key], ZERO) }
      true
    end

    def person_name(tax_user_id)
      return native_person_name(tax_user_id) unless tax_user_id.is_a?(Integer)

      link = @staff_links[tax_user_id]
      return link.employee.full_name if link&.employee

      email = row_emails[tax_user_id]
      email.presence || (transition? ? "Tax staff ID #{tax_user_id}" : "Tax user ##{tax_user_id}")
    end

    def row_emails
      @row_emails ||= @rows.each_with_object({}) { |row, emails| emails[row.tax_user_id] = row.email unless emails.key?(row.tax_user_id) }
    end

    def present(line)
      cost = line[:direct_cost] + line[:overhead_cost]
      margin = line[:fees] - cost
      presented = {
        key: line[:key],
        kind: line[:kind],
        company_id: line[:company_id],
        invoice_recipient_id: line[:invoice_recipient_id],
        tax_client_id: line[:tax_client_id],
        name: line[:name],
        hours: hours_string(line[:hours]),
        pending_hours: hours_string(line[:pending_hours]),
        direct_cost: money(line[:direct_cost]),
        overhead_cost: money(line[:overhead_cost]),
        cost: money(cost),
        fees: money(line[:fees]),
        tax_prep_fees: money(line[:tax_prep_fees]),
        other_fees: money(line[:fees] - line[:tax_prep_fees]),
        margin: money(margin),
        margin_percent: line[:fees].positive? ? percent(margin / line[:fees]) : nil,
        # Fees per counted hour: $0.00 for work that wasn't billed, nil only
        # when there are no counted hours to divide by.
        effective_rate: line[:hours].positive? ? money(line[:fees] / line[:hours]) : nil,
        people: line[:people].map do |person|
          person.merge(hours: hours_string(person[:hours]), approved_hours: hours_string(person[:approved_hours]),
                       pending_hours: hours_string(person[:pending_hours]), cost: money(person[:cost]))
        end
      }
      presented[:service_periods] = present_periods(line[:periods]) if line[:periods]
      presented[:native_tax_client_id] = line[:native_tax_client_id] if @native_ids
      presented
    end

    # One row per paid employee (however many Tax identities point at them),
    # and one row per Tax user who is not on payroll or not linked yet.
    def staff_summary(hours)
      groups = Hash.new { |hash, key| hash[key] = { counted: ZERO, pending: ZERO, tax_user_ids: [] } }
      hours.each do |(_bucket, tax_user_id), entry|
        key = staff_group_key(tax_user_id)
        group = groups[key]
        group[:counted] += entry[:counted]
        group[:pending] += entry[:pending]
        group[:tax_user_ids] |= [ tax_user_id ] if tax_user_id.is_a?(Integer)
      end

      groups.map do |(kind, id), entry|
        link = kind == :employee ? @staff_links[entry[:tax_user_ids].first] : @staff_links[id]
        status = if kind == :time_only then "time_only"
        elsif kind == :employee && link.nil? then "employee"
        else link ? link.disposition : "not_linked"
        end
        cost = kind == :employee ? employee_costs.fetch(id, nil) : nil
        per_hour = cost && entry[:counted].positive? ? cost[:total] / entry[:counted] : nil
        {
          key: "#{kind}:#{id}",
          tax_user_ids: entry[:tax_user_ids].sort,
          name: kind == :employee ? (link&.employee&.full_name || native_person_name("employee:#{id}")) : person_name(kind == :time_only ? "time_only:#{id}" : id),
          status: status,
          hours: hours_string(entry[:counted]),
          pending_hours: hours_string(entry[:pending]),
          pay: cost && money(cost[:pay]),
          employer_taxes: cost && money(cost[:employer_taxes]),
          employer_contributions: cost && money(cost[:employer_contributions]),
          cost: cost ? money(cost[:total]) : (kind == :employee ? money(ZERO) : nil),
          cost_per_hour: per_hour && money(per_hour)
        }
      end.sort_by { |person| person[:name].downcase }
    end

    def totals(lines, unlinked_fees, unallocated)
      hours = lines.sum(ZERO) { |line| line[:hours] }
      pending = lines.sum(ZERO) { |line| line[:pending_hours] }
      # Overhead moved onto clients is the same money, so count direct cost only.
      cost = lines.sum(ZERO) { |line| line[:direct_cost] } + unallocated.sum(ZERO) { |entry| entry[:cost] }
      fees = lines.sum(ZERO) { |line| line[:fees] } + unlinked_fees[:amount]
      tax_prep = lines.sum(ZERO) { |line| line[:tax_prep_fees] } + unlinked_fees[:tax_prep_amount]
      margin = fees - cost
      {
        hours: hours_string(hours),
        pending_hours: hours_string(pending),
        cost: money(cost),
        fees: money(fees),
        tax_prep_fees: money(tax_prep),
        other_fees: money(fees - tax_prep),
        margin: money(margin),
        margin_percent: fees.positive? ? percent(margin / fees) : nil,
        effective_rate: hours.positive? ? money(fees / hours) : nil
      }
    end

    # Which months in the period have been pulled from Tax, and how fresh.
    def coverage
      imports = WorkHourImport.succeeded.where(organization_id: @organization.id)
                              .where("range_start <= ? AND range_end >= ?", @period.end_date, @period.start_date)
                              .order(:finished_at, :id).pluck(:range_start, :range_end, :finished_at, :reconciliation)
      covered = Set.new
      imports.each do |first, last, _finished_at, reconciliation|
        ([ first, @period.start_date ].max..[ last, @period.end_date ].min).each { |date| covered << date }
        # Each import is applied in order, so a later one that saved those dates covers them again.
        uncover_held_dates!(covered, reconciliation) if transition?
      end
      covered_month = ->(month) { (month..month.end_of_month).all? { |date| covered.include?(date) } }
      missing = @period.months.reject { |month| covered_month.call(month) }
      months = nil
      if transition?
        months = @period.months.map { |month| [ month, @authority.classify_month(month, covered: covered_month.call(month)) ] }
        # A month entirely on Payroll's own time needs nothing from Tax. A
        # month changing over needs Tax's feed for the part still on Tax.
        missing = months.filter_map do |month, classification|
          month if classification == "missing" || (classification == "transition" && !legacy_dates_covered?(month, covered))
        end
      end
      result = {
        missing_months: missing.map { |month| month.strftime("%Y-%m") },
        missing_month_labels: missing.map { |month| month.strftime("%B %Y") },
        last_refreshed_at: imports.filter_map { |import| import[2] }.max&.iso8601,
        pending_hours: hours_string(@counted_rows.select(&:pending?).sum(ZERO) { |row| row.hours.to_d })
      }
      return result unless months

      result.merge(months: months.map do |month, classification|
        { month: month.strftime("%Y-%m"), label: month.strftime("%B %Y"), classification: classification }
      end)
    end

    # Whether Tax's feed covers every date of the month that is still on Tax:
    # up to the last switch date while there is a company-wide one, else the
    # whole month; never dates that haven't happened.
    def legacy_dates_covered?(month, covered)
      last = [ month.end_of_month, @authority.legacy_through, PayrollBusinessClock.today ].compact.min
      (month..last).all? { |date| covered.include?(date) }
    end

    # A refresh holds back rows dated on or after a person's switch date, so
    # dates it held for someone who is not (or no longer) switched have no Tax
    # row saved: they are not covered by that refresh.
    def uncover_held_dates!(covered, reconciliation)
      Array(reconciliation.is_a?(Hash) ? reconciliation["held_after_switch"] : nil).each do |entry|
        from = Date.iso8601(entry["from"].to_s)
        through = Date.iso8601(entry["through"].to_s)
        switch_date = @authority.date_for_tax_user(entry["tax_user_id"])
        (from..through).each { |date| covered.delete(date) unless @authority.native_on?(switch_date, date) }
      rescue Date::Error
        next
      end
    end

    # Payroll's own time is in use for the practice company (p2.07).
    def transition?
      return @transition unless @transition.nil?

      @authority = @practice_company && TimeAuthority.new(@practice_company)
      @transition = @authority&.active? || false
    end

    # Picks one source per person and date: Tax rows before the person's
    # switch date, Payroll time on and after it. Anything else is unresolved.
    def reconcile_time_sources!
      tax_users_by_employee = {}
      @staff_links.each_value do |link|
        (tax_users_by_employee[link.employee_id] ||= []) << link.tax_user_id if link.disposition == "employee"
      end
      @native = NativeTime.new(company: @practice_company, period: @period, tax_users_by_employee: tax_users_by_employee)
      counted = []
      unresolved = []
      @rows.each do |row|
        if @authority.native_on?(@authority.date_for_tax_user(row.tax_user_id), row.work_date)
          unresolved << [ row, "tax_after_switch" ]
        else
          counted << row
        end
      end
      @native.rows.each do |row|
        switch_date = if time_only?(row)
          @authority.date_for_time_only_user(row.user_id)
        else
          @authority.date_for_employee(tax_users_by_employee.fetch(row.employee_id, []))
        end
        if !@authority.native_on?(switch_date, row.work_date)
          unresolved << [ row, "payroll_before_switch" ]
        elsif row.approval_state.nil?
          unresolved << [ row, row.hold_reason || "review_not_approved" ]
        else
          counted << row
        end
      end
      @native_employee_keys = @native.rows.select { |row| row.employee_id && row.tax_user_id.is_a?(String) }
                                     .to_h { |row| [ row.employee_id, row.tax_user_id ] }
      @counted_rows = counted
      @unresolved = aggregate_unresolved(unresolved)
    end

    def aggregate_unresolved(entries)
      groups = {}
      entries.each do |row, reason|
        item = groups[[ reason, row.tax_user_id, source_of(row) ]] ||= { reason: reason, person_key: row.tax_user_id, source: source_of(row),
                                                                         hours: ZERO, rows: 0, from: row.work_date, through: row.work_date }
        item[:hours] += row.hours.to_d
        item[:rows] += 1
        item[:from] = [ item[:from], row.work_date ].min
        item[:through] = [ item[:through], row.work_date ].max
      end
      groups.values.sort_by { |item| [ UNRESOLVED_REASONS.keys.index(item[:reason]), item[:from], item[:person_key].to_s ] }
    end

    def time_only?(row)
      row.is_a?(NativeTime::Row) && row.source == "time_only"
    end

    def source_of(row)
      return "legacy" unless row.is_a?(NativeTime::Row)

      row.source == "time_only" ? "time_only" : "native"
    end

    def service_period_of(row)
      label = row.period_label.presence || NativeTime.period_label(row.period_type, row.period_start)
      label ? [ row.period_type, row.period_start, label ] : [ nil, nil, "No service period" ]
    end

    def native_person_name(key)
      kind, id = key.to_s.split(":", 2)
      if kind == "employee"
        @native&.employee_names&.dig(id.to_i) || "Employee ##{id}"
      else
        @native&.user_names&.dig(id.to_i) || boundary_user_names[id.to_i] || "User ##{id}"
      end
    end

    def staff_group_key(key)
      if key.is_a?(Integer)
        link = @staff_links[key]
        return link&.disposition == "employee" ? [ :employee, link.employee_id ] : [ :tax_user, key ]
      end

      kind, id = key.split(":", 2)
      [ kind == "employee" ? :employee : :time_only, id.to_i ]
    end

    def native_person_fields(person, key, entry)
      person.merge(
        tax_user_id: key.is_a?(Integer) ? key : nil,
        person_key: key.to_s,
        # Payroll employees and time-only contributors have nothing to link.
        linked: key.is_a?(Integer) ? person[:linked] : true,
        sources: present_sources(entry[:sources])
      )
    end

    def present_sources(sources)
      SOURCES.filter_map do |source|
        tally = sources[source]
        next if tally.nil? || (tally[:approved].zero? && tally[:pending].zero?)

        { source: source, hours: hours_string(tally[:approved]), pending_hours: hours_string(tally[:pending]) }
      end
    end

    def merged_periods(hours, bucket_key)
      merged = Hash.new { |hash, key| hash[key] = { approved: ZERO, pending: ZERO } }
      hours.each do |(key, _person), entry|
        next unless key == bucket_key

        entry[:periods].each do |period, tally|
          merged[period][:approved] += tally[:approved]
          merged[period][:pending] += tally[:pending]
        end
      end
      merged
    end

    def present_periods(periods)
      periods.sort_by { |(type, start, label), _tally| [ start ? 0 : 1, start || Date.new(1, 1, 1), type.to_s, label ] }
             .map do |(type, start, label), tally|
               { period_type: type, period_start: start&.iso8601, label: label, hours: hours_string(tally[:approved]),
                 pending_hours: hours_string(tally[:pending]) }
             end
    end

    def boundary_user_names
      @boundary_user_names ||= User.where(id: @authority.boundaries.filter_map(&:user_id)).to_h { |user| [ user.id, user.name.presence || user.email ] }
    end

    def time_sources_summary(hours)
      totals = Hash.new { |hash, key| hash[key] = { approved: ZERO, pending: ZERO } }
      hours.each_value do |entry|
        entry[:sources].each do |source, tally|
          totals[source][:approved] += tally[:approved]
          totals[source][:pending] += tally[:pending]
        end
      end
      names = @authority.boundaries.to_h do |boundary|
        key = @authority.subject_key(boundary)
        [ key, key && person_name(key) ]
      end
      {
        authority: @authority.as_json_summary(names: names),
        sources: SOURCES.map do |source|
          { source: source, hours: hours_string(totals[source][:approved]), pending_hours: hours_string(totals[source][:pending]) }
        end,
        unresolved: {
          hours: hours_string(@unresolved.sum(ZERO) { |item| item[:hours] }),
          items: @unresolved.map do |item|
            item.merge(person_key: item[:person_key].to_s, name: person_name(item[:person_key]), label: UNRESOLVED_REASONS.fetch(item[:reason]),
                       hours: hours_string(item[:hours]), from: item[:from].iso8601, through: item[:through].iso8601)
          end
        },
        corrections: { payroll: payroll_corrections.first(50), payroll_count: payroll_corrections.length, tax_refresh: tax_refresh_trace },
        history: history_summary
      }
    end

    # Corrections to Payroll time that reached the totals; work left out of
    # every total isn't listed.
    def payroll_corrections
      @payroll_corrections ||= @native.corrections(@counted_rows.grep(NativeTime::Row))
    end

    # What the latest bounded Tax refresh covering the period replaced, kept
    # and held back, with names.
    def tax_refresh_trace
      import = WorkHourImport.succeeded.where(organization_id: @organization.id).where.not(reconciliation: {})
                             .where("range_start <= ? AND range_end >= ?", @period.end_date, @period.start_date)
                             .order(finished_at: :desc, id: :desc).first
      return nil unless import

      named = lambda do |entries|
        Array(entries).map { |entry| entry.merge("name" => person_name(entry["tax_user_id"].to_i)) }
      end
      reconciliation = import.reconciliation
      {
        import_id: import.id, finished_at: import.finished_at&.iso8601, range_start: import.range_start.iso8601,
        range_end: import.range_end.iso8601, replaced_rows: reconciliation["replaced_rows"], inserted_rows: reconciliation["inserted_rows"],
        kept_absent: named.call(reconciliation["kept_absent"]), kept_after_switch: named.call(reconciliation["kept_after_switch"]),
        held_after_switch: named.call(reconciliation["held_after_switch"])
      }
    end

    # Imported Tax staff time (p2.06) beside the feed rows that count, month
    # by month, for dates still on Tax: denied entries and held corrections
    # are left out, as the feed leaves them out.
    def history_summary
      return nil unless TimekeepingHistoryEntryRevision.exists?(company_id: @practice_company.id)

      history = Hash.new(ZERO)
      Timekeeping::StaffTimeHistory.current_revisions(@practice_company).where(work_date: @period.range)
                                   .where("approval_status IS NULL OR approval_status <> 'denied'")
                                   # An entry still running has no time yet; the feed leaves it out too.
                                   .where("NOT (clock_in_at IS NOT NULL AND clock_out_at IS NULL) AND COALESCE(entry_status, '') <> 'open'")
                                   .pluck(:tax_user_id, :work_date, :recorded_minutes).each do |tax_user_id, work_date, minutes|
        # Time with no Tax user can only follow the company-wide date.
        switch_date = tax_user_id ? @authority.date_for_tax_user(tax_user_id) : @authority.company_date
        next if @authority.native_on?(switch_date, work_date)

        history[work_date.beginning_of_month] += BigDecimal(minutes) / 60
      end
      feed = Hash.new(ZERO)
      @counted_rows.each { |row| feed[row.work_date.beginning_of_month] += row.hours.to_d unless row.is_a?(NativeTime::Row) }
      {
        open_items: TimekeepingHistoryReconciliationItem.where(company_id: @practice_company.id, status: "open").count,
        months: @period.months.map do |month|
          { month: month.strftime("%Y-%m"), label: month.strftime("%B %Y"), history_hours: hours_string(history[month]),
            feed_hours: hours_string(feed[month]), difference: hours_string(feed[month] - history[month]) }
        end
      }
    end

    def money(value)
      decimal_string(value.to_d.round(2, :half_up), 2)
    end

    def hours_string(value)
      decimal_string(value.to_d.round(2, :half_up), 2)
    end

    def percent(ratio)
      decimal_string((ratio * 100).round(1, :half_up), 1)
    end

    # Exact decimal text (no float conversion) with a fixed number of places.
    def decimal_string(value, places)
      sign = value.negative? ? "-" : ""
      units, fraction = value.abs.to_s("F").split(".")
      "#{sign}#{units}.#{fraction.to_s.ljust(places, '0')[0, places]}"
    end
  end
end
