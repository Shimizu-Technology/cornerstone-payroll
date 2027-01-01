# frozen_string_literal: true

# An organization's Tax Practice settings (#978): one row per organization,
# edited by Tax admins. It holds the transmittal number prefix and running
# count, the firm details printed on Tax PDFs, the default tax year and which
# transmittal changes create a Tax Practice notification.
#
# Until a Tax admin saves settings, or the first transmittal is numbered,
# the organization has no row and the defaults apply (TR prefix, the
# organization's name as the firm name).
class TaxPracticeSetting < ApplicationRecord
  include TaxPracticeRecord

  DEFAULT_PREFIX = "TR"
  PREFIX_FORMAT = /\A[A-Z][A-Z0-9]{0,9}\z/
  EMAIL_FORMAT = /\A[^@\s]+@[^@\s]+\.[^@\s]+\z/
  HOSTING_REGION_POLICIES = %w[us_only us_preferred_interim_apac custom].freeze
  INFECTED_FILE_POLICIES = %w[delete_immediately quarantine_incident_hold].freeze
  REGION_FORMAT = /\A[a-z0-9][a-z0-9-]{0,63}\z/
  REGION_FIELDS = %i[
    expected_storage_region expected_backup_region expected_scan_region expected_database_region
  ].freeze
  EDITABLE = %i[
    transmittal_prefix firm_name firm_address firm_phone firm_hours firm_email pdf_footer_text transmittal_instructions
    payment_instructions default_tax_year notify_on_transmittal_sent notify_on_transmittal_acknowledged
    hosting_region_policy expected_storage_region expected_backup_region expected_scan_region expected_database_region
    default_consent_expiry_days return_retention_years archive_retention_years consent_retention_years
    audit_log_retention_years intake_unconverted_retention_days intake_rejected_retention_days
    public_intake_abandon_hours backup_object_lock_days infected_file_policy
    contractor_notice_version contractor_notice_acknowledged_at self_approval_policy
  ].freeze
  MAX_SEQUENCE = 999_999
  MAX_FOOTER_LENGTH = 300
  MAX_PAYMENT_INSTRUCTIONS = 1_000

  before_validation :normalize_fields

  validates :organization_id, uniqueness: true
  validates :self_approval_policy, inclusion: { in: TaxReturnReviewGuards::POLICIES }
  validates :transmittal_prefix, format: { with: PREFIX_FORMAT, message: "must be 1-10 capital letters or digits, starting with a letter" }
  validates :firm_name, length: { maximum: 200 }
  validates :firm_address, length: { maximum: 500 }
  validates :firm_phone, length: { maximum: 40 }
  validates :firm_hours, length: { maximum: 200 }
  validates :firm_email, length: { maximum: 320 }, format: { with: EMAIL_FORMAT }, allow_nil: true
  validates :pdf_footer_text, length: { maximum: MAX_FOOTER_LENGTH }
  validates :transmittal_instructions, length: { maximum: 2_000 }
  validates :payment_instructions, length: { maximum: MAX_PAYMENT_INSTRUCTIONS }
  validates :default_tax_year, numericality: { only_integer: true, in: 1990..2100 }, allow_nil: true
  validates :transmittal_sequence_year, numericality: { only_integer: true, in: 1990..2100 }, allow_nil: true
  validates :transmittal_sequence_last, numericality: { only_integer: true, in: 0..MAX_SEQUENCE }
  validates :hosting_region_policy, inclusion: { in: HOSTING_REGION_POLICIES }
  validates :expected_storage_region, :expected_backup_region, :expected_scan_region, :expected_database_region,
    presence: true, length: { maximum: 64 }, format: { with: REGION_FORMAT, message: "must be a lowercase region identifier (letters, digits, hyphens)" }
  validates :default_consent_expiry_days, numericality: { only_integer: true, in: 1..1_095 }
  validates :return_retention_years, :archive_retention_years, :consent_retention_years,
    numericality: { only_integer: true, in: 3..15 }
  validates :audit_log_retention_years, numericality: { only_integer: true, in: 6..15 }
  validates :intake_unconverted_retention_days, :intake_rejected_retention_days,
    numericality: { only_integer: true, in: 7..365 }
  validates :public_intake_abandon_hours, numericality: { only_integer: true, in: 1..168 }
  validates :backup_object_lock_days, numericality: { only_integer: true, in: 7..365 }
  validates :infected_file_policy, inclusion: { in: INFECTED_FILE_POLICIES }
  validates :contractor_notice_version, length: { maximum: 50 }, allow_nil: true

  # The organization's settings, or unsaved defaults when it has none; never
  # writes, so a read stays a read.
  def self.current_for(organization)
    for_organization(organization).first || new(organization_id: organization.id)
  end

  # Narrow read of the five non-PII hosting-region policy columns through the
  # STABLE SECURITY DEFINER tax_practice_region_policy_lookup function, uncached,
  # so OrganizationModuleSwitchService (running in Payroll's system scope) can
  # evaluate saved region policy without nesting scopes or spawning threads.
  def self.lookup_region_policy(organization)
    organization_id = organization.is_a?(Organization) ? organization.id : organization
    return new(organization_id: organization_id) unless organization_id.present?

    sql = sanitize_sql_array([
      "SELECT hosting_region_policy, expected_storage_region, expected_backup_region, " \
      "expected_scan_region, expected_database_region " \
      "FROM tax_practice_region_policy_lookup(?)",
      Integer(organization_id)
    ])
    row = uncached { connection.select_one(sql) }
    row ? new(row.symbolize_keys.merge(organization_id: organization_id)) : new(organization_id: organization_id)
  end

  # The "how to pay" text for a portal session's own organization, through the
  # narrow tax_portal_payment_instructions function: the portal has no policy
  # on this table, so it never reads the rest of the row. nil anywhere else.
  def self.portal_payment_instructions
    uncached { connection.select_value("SELECT tax_portal_payment_instructions()") }.presence
  end

  # The organization's settings row, created with the defaults if missing and
  # locked FOR UPDATE until the transaction ends. Concurrent callers (a
  # settings edit, transmittal numbering) wait for each other here; a
  # concurrent first insert is absorbed by ON CONFLICT DO NOTHING.
  def self.lock_for!(organization)
    raise ArgumentError, "lock_for! needs an open transaction" unless connection.transaction_open?

    organization_id = organization.is_a?(Organization) ? organization.id : organization
    insert_all([ { organization_id: organization_id } ], unique_by: :organization_id, returning: false)
    for_organization(organization_id).lock("FOR UPDATE").first!
  end

  # Assigns the edit and applies the same normalization a save would, so
  # changed? is false for an edit that only adds whitespace or changes case.
  def assign_normalized(attributes)
    assign_attributes(attributes)
    normalize_fields
    self
  end

  def firm_display_name
    firm_name.presence || organization&.name
  end

  # The next transmittal sequence for the year, counted per organization
  # whatever the prefix: past the stored count (so a deleted draft's number is
  # never reused) and past any number already taken. Call it on a row from
  # lock_for!; the caller saves the record. Past 999999 in a year it raises
  # TaxTransmittal::NumberingFailed.
  def next_transmittal_sequence!(year, highest_taken)
    last = transmittal_sequence_year == year ? transmittal_sequence_last : 0
    sequence = [ last, highest_taken.to_i ].max + 1
    raise TaxTransmittal::NumberingFailed, "Transmittal numbers for #{year} are used up" if sequence > MAX_SEQUENCE

    self.transmittal_sequence_year = year
    self.transmittal_sequence_last = sequence
    sequence
  end

  private

  def normalize_fields
    self.transmittal_prefix = transmittal_prefix.to_s.strip.upcase.presence || DEFAULT_PREFIX
    %i[firm_name firm_phone firm_hours pdf_footer_text].each { |field| self[field] = self[field].to_s.squish.presence }
    %i[firm_address transmittal_instructions payment_instructions].each { |field| self[field] = self[field].to_s.strip.presence }
    self.firm_email = firm_email.to_s.strip.downcase.presence
    self.hosting_region_policy = hosting_region_policy.to_s.strip.downcase.presence || "us_only"
    self.infected_file_policy = infected_file_policy.to_s.strip.downcase.presence || "delete_immediately"
    REGION_FIELDS.each { |field| self[field] = self[field].to_s.strip.downcase.presence }
    self.contractor_notice_version = contractor_notice_version.to_s.strip.presence
  end
end
