# frozen_string_literal: true

module TaxWorkHours
  # How a Tax refresh saves once the practice company uses Payroll's own time
  # (p2.07). Runs inside Importer#replace! under the organization lock, after
  # the switch dates were read there, so it also bounds a refresh that was
  # already fetching when a date was set.
  #
  # For each month fetched, person by person:
  # - Dates on or after a person's switch date belong to Payroll's time. Tax
  #   rows already stored there are left as they are, and Tax rows the feed
  #   still sends there are not saved; both are counted in reconciliation.
  # - Anyone the feed sent rows for (or lists in coverage.complete_user_ids)
  #   has their Tax-dated rows replaced, as before.
  # - Anyone stored but missing from the feed keeps their rows: Tax's feed
  #   picks people by today's role, so someone who left or changed role
  #   would otherwise lose earlier hours. Their rows go only when the feed
  #   proves complete coverage for that person and month.
  #
  # The same refresh run twice stores the same rows; each run records what it
  # replaced, kept and held back on its import.
  class BoundedReplace
    MAX_LISTED = 200

    attr_reader :reconciliation

    def initialize(import:, authority:, payloads:, rows:)
      @import = import
      @authority = authority
      @payloads = payloads
      @rows = rows
      @reconciliation = {}
    end

    # Returns the rows it inserted.
    def apply!
      stored = WorkHourRow.where(organization_id: @import.organization_id, work_date: @import.range_start..@import.range_end)
                          .pluck(:id, :tax_user_id, :work_date, :hours)
      delete_ids = []
      kept_absent = Hash.new { |hash, key| hash[key] = new_tally }
      kept_after_switch = Hash.new { |hash, key| hash[key] = new_tally }
      held = Hash.new { |hash, key| hash[key] = new_tally }
      inserted = []
      proven = Set.new

      @payloads.each do |first, last, payload|
        month_rows = @rows.select { |row| row[:work_date].between?(first, last) }
        complete = complete_user_ids(payload)
        proven.merge(complete)
        covered = month_rows.to_set { |row| row[:tax_user_id] } | complete

        stored.each do |id, tax_user_id, work_date, hours|
          next unless work_date.between?(first, last)

          if native?(tax_user_id, work_date)
            tally(kept_after_switch[tax_user_id], work_date, hours)
          elsif covered.include?(tax_user_id)
            delete_ids << id
          else
            tally(kept_absent[tax_user_id], work_date, hours)
          end
        end

        month_rows.each do |row|
          if native?(row[:tax_user_id], row[:work_date])
            tally(held[row[:tax_user_id]], row[:work_date], row[:hours])
          else
            inserted << row
          end
        end
      end

      delete_ids.each_slice(1_000) { |ids| WorkHourRow.where(id: ids).delete_all }
      inserted.each_slice(1_000) { |slice| WorkHourRow.insert_all!(slice) }

      @reconciliation = {
        "mode" => "bounded",
        "checked_at" => Time.current.iso8601,
        "company_switch_date" => @authority.company_date&.iso8601,
        "switch_dates" => @authority.boundaries.length,
        "replaced_rows" => delete_ids.length,
        "inserted_rows" => inserted.length,
        "complete_user_ids" => proven.to_a.sort.first(MAX_LISTED),
        "kept_absent" => listed(kept_absent),
        "kept_after_switch" => listed(kept_after_switch),
        "held_after_switch" => listed(held)
      }
      inserted
    end

    private

    def native?(tax_user_id, work_date)
      @authority.native_on?(@authority.date_for_tax_user(tax_user_id), work_date)
    end

    # Tax users the feed says it sent in full for the month, even with no rows.
    def complete_user_ids(payload)
      ids = payload.is_a?(Hash) && payload["coverage"].is_a?(Hash) ? payload["coverage"]["complete_user_ids"] : nil
      ids.is_a?(Array) ? ids.select { |id| id.is_a?(Integer) && id.positive? }.to_set : Set.new
    end

    def new_tally
      { rows: 0, hours: BigDecimal("0"), from: nil, through: nil }
    end

    def tally(entry, work_date, hours)
      entry[:rows] += 1
      entry[:hours] += hours.to_d
      entry[:from] = [ entry[:from], work_date ].compact.min
      entry[:through] = [ entry[:through], work_date ].compact.max
    end

    def listed(tallies)
      tallies.sort_by { |tax_user_id, _entry| tax_user_id }.first(MAX_LISTED).map do |tax_user_id, entry|
        { "tax_user_id" => tax_user_id, "rows" => entry[:rows], "hours" => entry[:hours].round(2).to_s("F"),
          "from" => entry[:from].iso8601, "through" => entry[:through].iso8601 }
      end
    end
  end
end
