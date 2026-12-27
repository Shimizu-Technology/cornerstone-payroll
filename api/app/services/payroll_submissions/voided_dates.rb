# frozen_string_literal: true

module PayrollSubmissions
  # A regular payroll for these dates was voided, and maybe replaced by a
  # correction run. A void releases the files' automatic link, so nothing
  # else stops a second regular run being started beside the replacement,
  # which could pay people twice. The client's files can't be imported into
  # a correction run, so staff enter the pay there, reading from the files.
  #
  # Only a regular payroll counts: a voided bonus, final, tips, commission or
  # adjustment run (or a correction of one) never stands in for the regular
  # payroll, so it doesn't stop one being started.
  class VoidedDates
    attr_reader :voided, :replacement

    def self.scope(company_id)
      PayPeriod.where(company_id: company_id, cycle: "regular", parallel_run: false, test_workspace_role: nil,
        correction_status: %w[correction voided]).order(:id)
    end

    # linked: the run the files are linked to, when there is one. runs: these
    # dates' voided and correction runs, when already loaded.
    def self.find(company_id:, start_date:, end_date:, linked: nil, runs: nil)
      runs = (runs || scope(company_id).where(start_date: start_date, end_date: end_date).to_a).dup
      runs.unshift(linked) if linked&.correction_status.in?(%w[voided correction]) && runs.exclude?(linked)
      roots = runs.map { |run| root_of(run) }.uniq.select { |root| regular_root?(root) }
      return if roots.empty?

      # A chain with a live replacement wins; otherwise the latest void.
      found = roots.map { |root| new(voided: root, replacement: live_correction(root)) }
      found.select(&:replacement).max_by { |dates| dates.replacement.id } || found.max_by { |dates| dates.voided.id }
    end

    # The run a correction chain started from: corrections point back to the
    # run they replace, which may itself be a voided correction.
    def self.root_of(run)
      seen = []
      while run.source_pay_period && seen.exclude?(run.id)
        seen << run.id
        run = run.source_pay_period
      end
      run
    end

    def self.regular_root?(root)
      root.run_purpose == "regular" && root.cycle == "regular" && !root.parallel_run? && root.test_workspace_role.nil?
    end

    # The live replacement anywhere in the chain, whatever its dates. A
    # replacement that was itself voided releases its original, so there is
    # none and the original is where Create Correction Run works again.
    def self.live_correction(root)
      descendants(root).select(&:correction_run?).max_by(&:id)
    end

    # Every run replacing the root, and runs replacing those.
    def self.descendants(root)
      seen = [ root.id ]
      found = []
      frontier = [ root.id ]
      until frontier.empty?
        children = PayPeriod.where(company_id: root.company_id, source_pay_period_id: frontier).where.not(id: seen).to_a
        found.concat(children)
        frontier = children.map(&:id)
        seen.concat(frontier)
      end
      found
    end

    def initialize(voided:, replacement:)
      @voided = voided
      @replacement = replacement
    end

    # The run whose page has a working Create Correction Run: the original,
    # or a voided run in its chain that nothing has replaced yet.
    def correction_from
      return voided if voided.can_create_correction_run?

      self.class.descendants(voided).sort_by(&:id).find(&:can_create_correction_run?) || voided
    end

    def message
      if replacement
        "#{voided_name} and payroll ##{replacement.id}#{other_dates(replacement)} replaced it. Open payroll ##{replacement.id} and enter the pay " \
          "on its worksheet, reading from these files. A replacement payroll can't import them."
      else
        target = correction_from
        "#{voided_name} and has no replacement yet. Open payroll ##{target.id}, choose Create Correction Run, then enter the pay " \
          "there, reading from these files."
      end
    end

    private

    def voided_name
      "Payroll ##{voided.id} for these dates was voided"
    end

    def other_dates(run)
      return "" if run.start_date == voided.start_date && run.end_date == voided.end_date

      " (#{run.start_date.strftime('%b %-d')} – #{run.end_date.strftime('%b %-d, %Y')})"
    end
  end
end
