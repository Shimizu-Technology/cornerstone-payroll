# frozen_string_literal: true

require_relative "../rls_task"

namespace :operating_profiles do
  desc "Read-only parity check comparing current operating profiles with legacy configuration and audited edits"
  RlsTask.system parity: :environment do
    result = ClientOperatingProfiles::ParityChecker.call
    result.differences.each do |diff|
      reason = " reason=#{diff.reason.inspect}" if diff.reason
      puts "DIFF  company_id=#{diff.company_id} name=#{diff.company_name.inspect} field=#{diff.field}#{reason}"
    end

    if result.passed?
      puts "OK    operating_profiles:parity checked=#{result.checked_count} skipped_test_workspaces=#{result.skipped_test_workspace_count} differences=0"
    else
      abort "FAIL  operating_profiles:parity checked=#{result.checked_count} skipped_test_workspaces=#{result.skipped_test_workspace_count} differences=#{result.differences.length}"
    end
  end
end
