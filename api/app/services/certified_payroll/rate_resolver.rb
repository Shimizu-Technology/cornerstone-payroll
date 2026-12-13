# frozen_string_literal: true

module CertifiedPayroll
  # SPEC §5.1. Resolve one line against the setup in effect on its local work
  # date. No switch changes, writes, weekly overtime or paycheck deductions.
  class RateResolver
    class Error < StandardError; end
    class InvalidInput < Error; end
    class MissingRate < Error; end
    class MissingRule < Error; end
    class AmbiguousRate < Error; end

    ZERO = BigDecimal("0")
    FUTURE_INPUTS = %i[apprentice ccpwr_floor parity_floor].freeze

    Floor = Data.define(:project_regime_id, :regime_key, :rule_set_id, :rule_set_version,
      :wage_determination_id, :wd_number, :modification_number, :wd_rate_id,
      :is_conformance, :conformance_sf1444_status, :base, :fringe,
      :excess_cash_offsets_fringe_allowed, :cash_fringe_required) do
      # The CCPWR layer has no WD. Its worker-specific floor arrives in CP-4.3.
      def with_cash_requirement(basic, credit)
        return self unless wage_determination_id

        offset = excess_cash_offsets_fringe_allowed ? basic - base : ZERO
        with(cash_fringe_required: [ fringe - credit - offset, ZERO ].max)
      end
    end

    Result = Data.define(:regime_floors, :binding_regime_keys, :employee_base_rate, :applied_basic_rate,
      :actual_plan_fringe_credit, :applied_wd_fringe_credit, :applied_cash_fringe_rate,
      :weighted_ot_floor_mode, :excess_cash_fringe_ot_treatment, :ccpwr_offsets_fringe, :hours, :trace) do
      def rule_set_versions
        regime_floors.to_h { |floor| [ floor.regime_key, floor.rule_set_version ] }.freeze
      end

      def classification_floor
        regime_floors.filter_map(&:base).max
      end

      def weighted_ot_floor
        classification_floor if weighted_ot_floor_mode == "per_classification_wd_floor"
      end

      # CP-1.4b must check the entire paycheck if any line has covered hours.
      def copeland_review_required?
        regime_floors.any? && (hours.nil? || hours.positive?)
      end

      # Keep all fractional cents. SPEC §5.2 rounds each workweek total once
      # (half up), then allocates cents back to lines in WeeklyCalculation.
      def unrounded_basic_amount
        hours && hours * applied_basic_rate
      end

      def unrounded_cash_fringe_amount
        hours && hours * applied_cash_fringe_rate
      end
    end

    def self.resolve(...)
      new(...).resolve
    end

    def initialize(company:, employee:, project:, classification:, work_date:, employee_base_rate:,
      hours: nil, plan_credit: ZERO, overrides: {})
      raise InvalidInput, "Expected a local work date" unless work_date.instance_of?(Date)
      raise InvalidInput, "A company and employee are required" unless company&.persisted? && employee&.persisted?

      { employee: employee, project: project, classification: classification }.each do |name, row|
        next if row.nil? || (row.persisted? && row.company_id == company.id)

        raise InvalidInput, "#{name} must belong to this company"
      end
      unless overrides.is_a?(Hash) && overrides.all? { |key, value| FUTURE_INPUTS.include?(key) && value.nil? }
        raise InvalidInput, "Rate overrides and paycheck deductions cannot be applied to gross certified rates"
      end

      @company_id = company.id
      @project = project
      @classification = classification
      @date = work_date
      @employee_base = decimal(:employee_base_rate, employee_base_rate)
      @credit = decimal(:plan_credit, plan_credit)
      @hours = decimal(:hours, hours) unless hours.nil?
    end

    def resolve
      # A mismatched RLS scope could hide every layer and make covered work
      # look private. Check the scope in force at query time.
      scope = TenantScope.current
      if scope && (scope.isolated? || (scope.company_id && scope.company_id != @company_id.to_s))
        raise InvalidInput, "The active tenant scope does not cover this company"
      end

      floors = floors_on_date
      basic = [ @employee_base, *floors.filter_map(&:base) ].max
      credit = floors.empty? ? ZERO : @credit
      applied = [ credit, floors.filter_map(&:fringe).max || ZERO ].min
      # With nil CCPWR/parity inputs B_offsettable is B. Each layer tests the
      # same cash and credit independently. Only the largest shortfall is due.
      floors = floors.map { |floor| floor.with_cash_requirement(basic, credit) }.freeze
      cash = floors.filter_map(&:cash_fringe_required).max || ZERO
      binding = floors.filter_map do |floor|
        floor.regime_key if floor.base == basic || (cash.positive? && floor.cash_fringe_required == cash)
      end.uniq

      Result.new(regime_floors: floors, binding_regime_keys: binding.freeze,
        employee_base_rate: @employee_base, applied_basic_rate: basic,
        actual_plan_fringe_credit: credit, applied_wd_fringe_credit: applied, applied_cash_fringe_rate: cash,
        weighted_ot_floor_mode: @project&.weighted_ot_floor_mode&.dup&.freeze,
        excess_cash_fringe_ot_treatment: @project&.excess_cash_fringe_ot_treatment&.dup&.freeze,
        ccpwr_offsets_fringe: floors.any? { |floor| floor.regime_key == "guam_h2b_ccpwr" } && @project.ccpwr_offsets_fringe,
        hours: @hours, trace: trace(floors, basic, credit, cash))
    end

    private

    def decimal(name, value)
      number = BigDecimal(value, exception: false) if value.is_a?(BigDecimal) || value.is_a?(Integer) || value.is_a?(String)
      return number if number&.finite? && !number.negative? && number == number.round(4, BigDecimal::ROUND_HALF_UP)

      raise InvalidInput, "#{name} must be a non-negative decimal with at most four decimal places"
    end

    def active_on_date(scope)
      scope.where(company_id: @company_id, project_id: @project.id, effective_on: ..@date)
        .where("ends_on IS NULL OR ends_on >= ?", @date)
    end

    def floors_on_date
      return [] unless @project

      layers = active_on_date(CertifiedPayrollProjectRegime).ordered.to_a
      raise InvalidInput, "A covered line requires a classification" if layers.any? && !@classification

      layers.map { |layer| floor_for(layer) }
    end

    def floor_for(layer)
      rules = Rules.for(layer.regime_key, on: @date)
      offset = rules.params["excess_cash_offsets_fringe_allowed"]
      unless [ true, false ].include?(offset)
        raise MissingRule, "Missing or invalid fringe offset rule for #{layer.regime_key} v#{rules.version} on #{@date}"
      end

      unless layer.regime_key == "guam_h2b_ccpwr"
        wd = sole(active_on_date(layer.wage_determinations), "WD for #{layer.regime_key} layer #{layer.id}")
        rate = sole(wd.rates.where(company_id: @company_id, classification_id: @classification.id),
          "rate for #{@classification.code} on #{wd.label}")
        if rate.conformance_sf1444_status == "denied"
          raise MissingRate, "SF-1444 conformance denied for #{@classification.code} on #{wd.label} on #{@date}"
        end
      end

      Floor.new(project_regime_id: layer.id, regime_key: layer.regime_key.freeze,
        rule_set_id: rules.rule_set_id, rule_set_version: rules.version,
        wage_determination_id: wd&.id, wd_number: wd&.wd_number&.freeze,
        modification_number: wd&.modification_number&.freeze, wd_rate_id: rate&.id,
        is_conformance: rate&.is_conformance, conformance_sf1444_status: rate&.conformance_sf1444_status&.freeze,
        base: rate&.basic_hourly_rate, fringe: rate&.fringe_hourly_rate,
        excess_cash_offsets_fringe_allowed: offset, cash_fringe_required: nil)
    rescue Rules::NotFound => e
      raise MissingRule, e.message
    end

    def sole(scope, description)
      scope.sole
    rescue ActiveRecord::RecordNotFound
      raise MissingRate, "Missing #{description} on #{@date}"
    rescue ActiveRecord::SoleRecordExceeded
      raise AmbiguousRate, "Multiple matches for #{description} on #{@date}"
    end

    def trace(floors, basic, credit, cash)
      lines = [ "#{@date} employee base #{@employee_base.to_s('F')}" ]
      if floors.empty?
        minimum = PayrollWageWarnings.floor_on(@date)
        lines << "Private work. Guam minimum wage #{minimum ? minimum.to_s('F') : 'unknown'}"
        lines << "Employee base is below the Guam minimum wage" if minimum && basic < minimum
      end
      floors.each do |floor|
        source = "#{floor.regime_key} v#{floor.rule_set_version}"
        unless floor.wage_determination_id
          lines << "#{source} no worker CCPWR or parity floor supplied"
          next
        end

        lines << "#{source} #{floor.wd_number} Mod #{floor.modification_number} " \
          "base #{floor.base.to_s('F')} fringe #{floor.fringe.to_s('F')} " \
          "offset #{floor.excess_cash_offsets_fringe_allowed} cash required #{floor.cash_fringe_required.to_s('F')}"
      end
      lines << "Basic #{basic.to_s('F')} plan credit #{credit.to_s('F')} cash fringe #{cash.to_s('F')}"
      lines.map(&:freeze).freeze
    end
  end
end
