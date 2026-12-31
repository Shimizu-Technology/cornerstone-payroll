# frozen_string_literal: true

# The rules for who owns a paycheck's paid time off, written as a small model
# with no database and no app code. paid_time_off_model_spec.rb runs the same
# steps through the app and compares the two after every one.
#
# One person with two jobs, Floor at $20 and Cook at $25. `foreign` means the
# last import or timecard isn't this client's own kind of file. `extra` is the
# client's own hours in the worked hours, all of them on Floor.
PaidTimeOffModel = Struct.new(:pto, :job, :owner, :sent, :worked, :source, :foreign, :extra, keyword_init: true) do
  self::RATES = { floor: 20, cook: 25 }.freeze

  def self.start(hours, source)
    new(pto: 0, job: nil, owner: nil, sent: nil, worked: { floor: hours }, source: source, foreign: false, extra: 0)
  end

  def gross
    worked.sum { |name, hours| hours * self.class::RATES.fetch(name) } + (job ? pto * self.class::RATES.fetch(job) : 0)
  end

  # Shown in the review of an answer: staff own the hours and the client's
  # answer isn't the one staff last dealt with.
  def notice?(answer)
    owner == :staff && !sent.nil? && sent != answer
  end

  # Client hours can't go on beside staff's, or beside the file's own.
  def refuses_answer?(file)
    owner == :staff || file.positive?
  end

  def type(hours)
    put(hours, :floor, :staff)
  end

  # Reworking somebody's worked hours by hand makes the client's hours staff's.
  def move_worked_hours
    change(worked: worked.to_h { |name, hours| [ name == :floor ? :cook : :floor, hours ] }, source: :manual, owner: owner == :client ? :staff : owner)
  end

  def timecard(keep: false)
    return keep_saved if keep && source != :timecard

    change(worked: { cook: 5 }, source: :timecard, foreign: true)
  end

  def recalculate
    dup
  end

  # Replacing hours that aren't this file's own kind, or staff's paid time off.
  def overwrites?(file)
    foreign || (owner == :staff && file.positive? && file != pto)
  end

  # keep: staff keep the saved worked hours when the import asks.
  # answer: hours the client sent with the file, or nil for staff's own upload.
  # approve: { hours:, job: }, or nil when declined or nothing was sent.
  def import(file, hours:, source:, keep: false, answer: nil, approve: nil)
    return dup if answer.nil? && owner == :client && file.positive? && !keeps?(keep, answer, source)

    after = keeps?(keep, answer, source) ? keep_saved : replace(file, hours, source)
    unless answer.nil?
      after = after.put(0, nil, nil) if owner == :client && after.pto == pto && after.owner != :file
      after = after.put(approve[:hours], approve[:job], :client) if approve
      after = after.change(sent: answer) unless sent.nil? && answer.zero?
    end
    after
  end

  # The next answer, when the file leaves this person out: only what the client
  # added comes off.
  def left_out(answer:, approve: nil)
    after = change(worked: { floor: worked.fetch(:floor) - extra }, extra: 0)
    after = after.put(0, nil, nil) if owner == :client
    after = after.put(approve[:hours], approve[:job], :client) if approve
    sent.nil? && answer.zero? ? after : after.change(sent: answer)
  end

  # The client's extra hours beside this file's.
  def with_extra(hours)
    added = hours.zero? ? worked : { floor: worked.fetch(:floor) + hours }
    change(worked: added, extra: hours)
  end

  # Staff's own upload never adds paid time off beside the client's.
  def refuses_file?(file, keep: false, source: nil)
    owner == :client && file.positive? && !keeps?(keep, nil, source)
  end

  def keeps?(keep, answer, source)
    # In a review, agreeing to replace another source's hours settles both.
    keep && self.source != source && (answer.nil? || !foreign)
  end

  def keep_saved
    change(owner: owner && :staff)
  end

  def put(hours, name, by)
    hours.zero? ? change(pto: 0, job: nil, owner: nil) : change(pto: hours, job: name, owner: by)
  end

  def change(**values)
    self.class.new(**to_h, **values)
  end

  private

  def replace(file, hours, source)
    after = change(worked: { floor: hours }, source: source, foreign: false)
    return after if owner == :client && file.zero?
    return after if owner == :staff && (file.zero? || file == pto)

    after.put(file, :floor, :file)
  end
end
