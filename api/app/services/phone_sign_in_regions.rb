# frozen_string_literal: true

# Which phone numbers an employee may sign up with (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md):
# the regions in config/phone_sign_in_regions.yml that PHONE_SIGN_IN_REGIONS
# turns on. Only new sign-ups are checked, so turning a region off never
# locks out a login that already uses it.
module PhoneSignInRegions
  CONFIG_PATH = Rails.root.join("config/phone_sign_in_regions.yml")
  DEFAULT = "US,GU,MP"
  E164 = /\A\+[1-9]\d{6,14}\z/

  module_function

  def catalog
    @catalog ||= YAML.safe_load_file(CONFIG_PATH).fetch("regions").freeze
  end

  # The turned-on region codes, in catalog order; unknown codes are ignored.
  def enabled(env: ENV)
    wanted = env.fetch("PHONE_SIGN_IN_REGIONS", DEFAULT).to_s.split(",").map { |code| code.strip.upcase }
    catalog.keys.select { |code| wanted.include?(code) }
  end

  def labels(env: ENV)
    enabled(env: env).map { |code| catalog.fetch(code).fetch("label") }
  end

  # The catalog region an E.164 number belongs to, or nil. A region that
  # names its area codes wins over one that excludes them.
  def region_for(phone)
    return unless phone.is_a?(String) && E164.match?(phone)

    matches = catalog.select { |_code, region| member?(region, phone) }
    (matches.find { |_code, region| region["area_codes"] } || matches.first)&.first
  end

  def allowed?(phone, env: ENV)
    code = region_for(phone)
    code.present? && enabled(env: env).include?(code)
  end

  def member?(region, phone)
    prefix = "+#{region.fetch('calling_code')}"
    return false unless phone.start_with?(prefix)

    national = phone.delete_prefix(prefix)
    return false if region["national_length"] && national.length != region["national_length"]
    return false unless nanp_shape?(region, national)
    return Array(region["area_codes"]).any? { |area| national.start_with?(area) } if region["area_codes"]

    Array(region["excluded_area_codes"]).none? { |area| national.start_with?(area) }
  end

  # A +1 number's area code and exchange can't start with 0 or 1, and N11
  # and N9X area codes are service codes, not phones.
  def nanp_shape?(region, national)
    return true unless region.fetch("calling_code") == "1"

    national.match?(/\A[2-9]\d{2}[2-9]\d{6}\z/) && !national.match?(/\A[2-9]11/) && !national.match?(/\A[2-9]9\d/)
  end
end
