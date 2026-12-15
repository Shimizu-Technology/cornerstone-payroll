# frozen_string_literal: true

require_relative "../rls_task"

namespace :payroll do
  desc "Read-only pre-deploy gate for the fixed pay stub line order (#1334); exits 1 when a saved stub or check package would change"
  RlsTask.system line_order_rollout_check: :environment do
    status = PayrollLineOrderRolloutCheck.cli
    exit status unless status.zero?
  end
end
