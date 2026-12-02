# frozen_string_literal: true

class W4WithholdingLetterTimeline
  def initialize(employee)
    @employee = employee
  end

  def governing_on(date, excluding_letter_id: nil, prospective_rehire: false, before_order: nil)
    effective = ordered_letters(excluding_letter_id: excluding_letter_id).select do |letter, order|
      letter.effective_on < date || (letter.effective_on == date && (!before_order || order < before_order))
    end.map(&:first)
    return if effective.empty?

    cutoff = expired_lock_in_cutoff(date)
    if prospective_rehire && @employee.termination_date && date > (@employee.termination_date >> 12)
      cutoff = date
    end
    return effective.last unless cutoff

    effective.reverse.find { |letter| letter.received_on >= cutoff } ||
      effective.last&.then { |letter| letter if letter.release? }
  end

  def active_on(date, **options)
    letter = governing_on(date, **options)
    letter unless letter&.release?
  end

  def original_order(letter)
    while letter.corrects_letter_id
      letter = letter.corrects_letter
    end
    letter.id
  end

  # A correction replaces its predecessor's date and terms, while retaining
  # the agency action's order relative to other letters on the same date.
  def ordered_letters(excluding_letter_id: nil)
    rows = @employee.employee_withholding_letters.to_a.select(&:persisted?)
    parents = rows.index_by(&:id)
    corrected_ids = rows.filter_map(&:corrects_letter_id).to_set
    rows.excluding(parents[excluding_letter_id]).reject { |row| corrected_ids.include?(row.id) }.map do |row|
      ancestor = row
      ancestor = parents.fetch(ancestor.corrects_letter_id) while ancestor.corrects_letter_id
      [ row, ancestor.id ]
    end.sort_by { |row, order| [ row.effective_on, order ] }
  end

  def election_on(date, elections, letter)
    forms = elections.reject(&:employee_withholding_letter_id)
    return forms.first unless letter

    agency = elections.find { |row| row.employee_withholding_letter_id == letter.id }
    if letter.release?
      return forms.find { |row| furnished_after_release?(row, letter) ||
        (row.source == "system_exempt_lapse" && row.effective_on >= letter.effective_on) } || agency
    end

    comparison = W4WithholdingComparison.new(employee: @employee, as_of: date)
    if letter.letter_type == "modification"
      return forms.find do |row|
        row.w4_signed_on && row.w4_signed_on >= letter.effective_on && row.effective_on >= letter.effective_on &&
          more?(row, letter, comparison)
      end || agency
    end

    # A qualifying W-4 can arrive during the notice window. At the start of
    # the initial lock-in, compare only the employee election then in effect.
    previous_release = ordered_letters.reverse.find do |row, _|
      row.release? && row.effective_on < letter.effective_on
    end&.first
    forms = forms.select { |row| furnished_after_release?(row, previous_release) } if previous_release
    at_start = forms.find do |row|
      row.effective_on <= letter.effective_on && (!row.w4_signed_on || row.w4_signed_on <= letter.effective_on)
    end
    candidates = forms.take_while { |row| row.effective_on >= letter.effective_on }
    candidates << at_start if at_start && !candidates.include?(at_start)
    candidates.find do |row|
      row.id == letter.comparison_grid&.fetch("retained_election_id", nil) ||
        more?(row, letter, comparison)
    end || agency || retained_floor(letter)
  end

  private

  def more?(row, letter, comparison)
    return false if row.withholding_exempt || row.source.in?(%w[default_withholding system_exempt_lapse])

    comparison.call(row.profile_attributes.merge(row.election_only_attributes), letter.election_values)["result"] == "more"
  end

  def retained_floor(letter)
    # A kept letter has no agency election. If a later ordinary W-4 no longer
    # qualifies, retain the verified higher election on file.
    id = letter.comparison_grid&.fetch("retained_election_id", nil)
    @employee.employee_w4_elections.find_by(id: id) if id
  end

  def furnished_after_release?(row, letter)
    row.w4_signed_on && row.w4_signed_on >= letter.effective_on &&
      (row.received_on || row.w4_signed_on) >= letter.effective_on
  end

  def expired_lock_in_cutoff(date)
    rehires = @employee.employee_status_events.where(HrEmploymentSpan::REHIRE_EVENT)
      .where(effective_date: ..date).order(effective_date: :desc, id: :desc)
    rehires.each do |event|
      separation = HrEmploymentSpan.new(@employee, event).previous_separation
      return event.effective_date if separation && event.effective_date > (separation.effective_date >> 12)
    end
    nil
  end
end
