# frozen_string_literal: true

require "json"

namespace :operations do
  namespace :tax_cutover do
    desc "Read-only Tax cutover readiness (ORGANIZATION_ID, PRACTICE_COMPANY_ID, MODE=pre_cutover|post_cutover_retirement, ALLOW_DEMO=1)"
    task preflight: :environment do
      result = TaxCutover::ReadinessChecker.from_env.call
      puts JSON.pretty_generate(result)
    rescue TaxCutover::ReadinessChecker::InvalidArguments => error
      puts JSON.pretty_generate(ok: false, error: error.code)
      abort "Tax cutover preflight refused: #{error.code}"
    end
  end
end
