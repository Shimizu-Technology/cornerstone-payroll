# frozen_string_literal: true

namespace :tenant_logos do
  desc "Idempotently generate Home Screen, manifest, and favicon icon variants for companies with an uploaded logo"
  task backfill_variants: :environment do
    company_id = ENV["COMPANY_ID"].presence
    storage = TenantLogoStorageService.new
    counts = { updated: 0, skipped: 0, failed: 0 }

    TenantScope.as_system(reason: "Backfill tenant brand logo icon variants") do
      scope = Company.where.not(brand_logo_storage_key: nil).order(:id)
      scope = scope.where(id: company_id.to_i) if company_id

      scope.find_each do |company|
        result = storage.backfill_variants!(company)
        case result
        when :updated
          counts[:updated] += 1
          puts "[tenant_logos:backfill_variants] company=#{company.id} updated"
        when :skipped
          counts[:skipped] += 1
          puts "[tenant_logos:backfill_variants] company=#{company.id} skipped (already current)"
        end
      rescue StandardError => e
        counts[:failed] += 1
        warn "[tenant_logos:backfill_variants] company=#{company.id} failed: #{e.class}: #{e.message}"
      end
    end

    puts "[tenant_logos:backfill_variants] done updated=#{counts[:updated]} skipped=#{counts[:skipped]} failed=#{counts[:failed]}"
    abort("One or more companies failed variant backfill") if counts[:failed].positive?
  end
end
