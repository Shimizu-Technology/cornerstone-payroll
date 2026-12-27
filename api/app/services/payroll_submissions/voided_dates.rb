# frozen_string_literal: true

module PayrollSubmissions
  # A payroll for these dates was voided, and maybe replaced by a correction
  # run. A void releases the files' automatic link, so nothing else stops a
  # second regular run being started beside the replacement, which could pay
  # people twice. The client's files can't be imported into a correction
  # run, so staff enter the pay there, reading from the files.
  class VoidedDates
    attr_reader :voided, :replacement

    def self.scope(company_id)
      PayPeriod.where(company_id: company_id, cycle: "regular", parallel_run: false, test_workspace_role: nil,
        correction_status: %w[correction voided]).preload(:source_pay_period).order(:id)
    end

    # linked: the run the files are linked to, when there is one. runs: these
    # dates' voided and correction runs, when already loaded.
    def self.find(company_id:, start_date:, end_date:, linked: nil, runs: nil)
      runs = (runs || scope(company_id).where(start_date: start_date, end_date: end_date).to_a).dup
      runs.unshift(linked) if linked&.correction_status == "voided" && runs.exclude?(linked)
      return if runs.empty?

      replacement = runs.select { |run| run.correction_status == "correction" }.max_by(&:id)
      voided = replacement&.source_pay_period || runs.select { |run| run.correction_status == "voided" }.max_by(&:id)
      new(voided: voided, replacement: replacement)
    end

    def initialize(voided:, replacement:)
      @voided = voided
      @replacement = replacement
    end

    def message
      if replacement
        "#{voided_name} and payroll ##{replacement.id} replaced it. Open payroll ##{replacement.id} and enter the pay on its " \
          "worksheet, reading from these files. A replacement payroll can't import them."
      else
        "#{voided_name} and has no replacement yet. Open payroll ##{voided.id}, choose Create Correction Run, then enter the pay " \
          "there, reading from these files."
      end
    end

    private

    def voided_name
      voided ? "Payroll ##{voided.id} for these dates was voided" : "A payroll for these dates was voided"
    end
  end
end
