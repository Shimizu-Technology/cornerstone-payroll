# frozen_string_literal: true

class W4WithholdingLetterTimeline
  def initialize(employee)
    @employee = employee
  end

  def governing_on(date, excluding_letter_id: nil, prospective_rehire: false)
    rows = @employee.employee_withholding_letters.to_a.reject { |row| row.id == excluding_letter_id }
    return if rows.empty?

    corrected_ids = rows.filter_map(&:corrects_letter_id).to_set
    cutoff = expired_lock_in_cutoff(date)
    if prospective_rehire && @employee.termination_date && date > (@employee.termination_date >> 12)
      cutoff = @employee.termination_date
    end
    effective = rows.reject { |letter| corrected_ids.include?(letter.id) }
      .select { |letter| letter.effective_on <= date }.sort_by { |letter| [ letter.effective_on, letter.id ] }
    return effective.last unless cutoff

    effective.reverse.find { |letter| letter.received_on > cutoff } ||
      effective.last&.then { |letter| letter if letter.release? }
  end

  def active_on(date, **options)
    letter = governing_on(date, **options)
    letter unless letter&.release?
  end

  # The raw timeline can contain a future election written before a letter was
  # recorded, or an election linked to a corrected letter. Neither may silently
  # replace the governing agency election.
  def election_on(date, elections, letter)
    forms = elections.reject(&:employee_withholding_letter_id)
    return forms.first unless letter

    agency = elections.find { |row| row.employee_withholding_letter_id == letter.id }
    if letter.release?
      return forms.find do |row|
        row.w4_signed_on && row.w4_signed_on >= letter.effective_on &&
          (row.received_on || row.w4_signed_on) >= letter.effective_on
      end || agency
    end

    retained = forms.find { |row| row.id == letter.comparison_grid&.fetch("retained_election_id", nil) }
    baseline = retained || agency
    candidates = forms.select do |row|
      row.id == retained&.id || (row.w4_signed_on && row.w4_signed_on >= letter.effective_on &&
        row.effective_on >= (baseline&.effective_on || letter.effective_on))
    end
    candidates.find do |row|
      row.id == retained&.id ||
        (!row.withholding_exempt && W4WithholdingComparison.new(employee: @employee, as_of: date)
          .call(row.profile_attributes.merge(row.election_only_attributes), letter.election_values)["result"] == "more")
    end || baseline
  end

  private

  def expired_lock_in_cutoff(date)
    rehires = @employee.employee_status_events.where(HrEmploymentSpan::REHIRE_EVENT)
      .where(effective_date: ..date).order(effective_date: :desc, id: :desc)
    rehires.each do |event|
      separation = HrEmploymentSpan.new(@employee, event).previous_separation
      return separation.effective_date if separation && event.effective_date > (separation.effective_date >> 12)
    end
    nil
  end
end
