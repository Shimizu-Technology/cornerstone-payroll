# frozen_string_literal: true

# A company's saved starting point for a recurring standalone payment, such as
# a monthly GRT check (Checks & payments Phase D). Choosing it prefills the
# payee, type, period and memo; staff still type the date and amount and
# confirm the check number. The database keeps the payee in the same company.
class CheckPaymentTemplate < ApplicationRecord
  PERIOD_KINDS = %w[none month quarter year].freeze
  # Placeholders a memo pattern may use, and the period kinds that fill them.
  MEMO_TOKENS = {
    "{Month}" => %w[month],
    "{Quarter}" => %w[quarter],
    "{Year}" => %w[month quarter year]
  }.freeze
  TOKEN_PATTERN = /\{[^{}]*\}/

  belongs_to :company
  belongs_to :check_payee, inverse_of: :templates
  belongs_to :created_by_user, class_name: "User", optional: true
  belongs_to :updated_by_user, class_name: "User", optional: true

  normalizes :name, with: ->(name) { name.to_s.squish }
  normalizes :memo_pattern, with: ->(pattern) { pattern.to_s.squish.presence }
  normalizes :default_description, with: ->(text) { text.to_s.strip.presence }

  validates :name, presence: true, length: { maximum: 255 }
  validates :check_type, inclusion: { in: NonEmployeeCheck::CHECK_TYPES }
  validates :payment_period_type, inclusion: { in: PERIOD_KINDS }
  validates :memo_pattern, length: { maximum: 200 }, allow_nil: true
  validate :name_unique_in_company
  validate :payee_in_same_company
  validate :active_template_uses_active_payee
  validate :memo_tokens_fit_period_kind

  scope :active, -> { where(active: true) }
  scope :ordered, -> { order(Arel.sql("lower(name)"), :id) }

  # The period a new payment from this template defaults to: the last full
  # month, quarter or year before Guam-local today. January defaults to
  # December of the prior year.
  def self.default_period(kind, today: PayrollBusinessClock.today)
    case kind
    when "month"
      last_month = today.prev_month
      { tax_year: last_month.year, tax_month: last_month.month }
    when "quarter"
      last_quarter = today.beginning_of_quarter.prev_day
      { tax_year: last_quarter.year, tax_quarter: ((last_quarter.month - 1) / 3) + 1 }
    when "year"
      { tax_year: today.year - 1 }
    else
      {}
    end
  end

  # The fields a new payment from this template starts with, for the given
  # period (or the default one). Raises ArgumentError for a period that
  # doesn't fit the template, or for a deactivated template or payee.
  def prefill(tax_year: nil, tax_month: nil, tax_quarter: nil, today: PayrollBusinessClock.today)
    raise ArgumentError, "This template is deactivated" unless active?
    raise ArgumentError, "This template's saved payee is deactivated" unless check_payee.active?

    given = { tax_year: tax_year, tax_month: tax_month, tax_quarter: tax_quarter }.compact_blank
    period = given.empty? ? self.class.default_period(payment_period_type, today: today) : parse_period(given)
    {
      check_payment_template_id: id,
      check_payee_id: check_payee_id,
      payable_to: check_payee.name,
      check_type: check_type,
      payment_period_type: payment_period_type,
      tax_year: period[:tax_year],
      tax_month: period[:tax_month],
      tax_quarter: period[:tax_quarter],
      memo: render_memo(**period),
      description: default_description,
      period_defaulted: given.empty?
    }
  end

  def render_memo(tax_year: nil, tax_month: nil, tax_quarter: nil)
    return nil if memo_pattern.blank?

    memo_pattern
      .gsub("{Month}") { Date::MONTHNAMES[tax_month.to_i].to_s }
      .gsub("{Quarter}") { tax_quarter.present? ? "Q#{tax_quarter}" : "" }
      .gsub("{Year}") { tax_year.to_s }
      .squish
  end

  private

  PERIOD_FIELDS = {
    "none" => [],
    "month" => %i[tax_year tax_month],
    "quarter" => %i[tax_year tax_quarter],
    "year" => %i[tax_year]
  }.freeze
  PERIOD_RANGES = { tax_year: 2000..2100, tax_month: 1..12, tax_quarter: 1..4 }.freeze

  def parse_period(given)
    required = PERIOD_FIELDS.fetch(payment_period_type)
    extra = given.keys - required
    raise ArgumentError, "A #{period_label} template takes no #{extra.map { |f| f.to_s.delete_prefix('tax_') }.join(' or ')}" if extra.any?
    missing = required - given.keys
    raise ArgumentError, "Give the #{missing.map { |f| f.to_s.delete_prefix('tax_') }.join(' and ')} too" if missing.any?

    given.to_h do |field, value|
      number = Integer(value.to_s, 10, exception: false)
      raise ArgumentError, "#{field.to_s.delete_prefix('tax_').capitalize} must be a whole number in #{PERIOD_RANGES[field]}" unless PERIOD_RANGES[field].cover?(number)

      [ field, number ]
    end
  end

  def name_unique_in_company
    return if name.blank? || company_id.blank?

    others = self.class.where(company_id: company_id).where("lower(name) = ?", name.downcase)
    others = others.where.not(id: id) if persisted?
    errors.add(:name, "is already used by another template") if others.exists?
  end

  def payee_in_same_company
    return if check_payee.nil? || check_payee.company_id == company_id

    errors.add(:check_payee, "must be one of this client's saved payees")
  end

  def active_template_uses_active_payee
    return unless active? && check_payee && !check_payee.active?

    errors.add(:check_payee, "is deactivated; choose an active saved payee")
  end

  def memo_tokens_fit_period_kind
    return if memo_pattern.blank?

    memo_pattern.scan(TOKEN_PATTERN).uniq.each do |token|
      kinds = MEMO_TOKENS[token]
      if kinds.nil?
        errors.add(:memo_pattern, "has an unknown placeholder #{token}; use #{MEMO_TOKENS.keys.join(', ')}")
      elsif !kinds.include?(payment_period_type)
        errors.add(:memo_pattern, "uses #{token}, which a #{period_label} template doesn't have")
      end
    end
    errors.add(:memo_pattern, "has an unmatched brace") if memo_pattern.gsub(TOKEN_PATTERN, "").match?(/[{}]/)
  end

  def period_label
    payment_period_type == "none" ? "no-period" : "#{payment_period_type}ly"
  end
end
