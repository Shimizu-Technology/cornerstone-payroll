# frozen_string_literal: true

# Wire the Tax Documents Vault malware scanner from UPLOAD_SCANNER on boot
# (p2.06b). Stays inert (adapter stays nil -> Noop -> fail-closed 503 for Tax
# uploads) when UPLOAD_SCANNER is unset or "noop".
#
# Payroll's ClientDocumentScanner.adapter is intentionally left untouched so
# enabling UPLOAD_SCANNER=guardduty for Tax Practice does not disrupt existing
# Payroll uploads while UPLOAD_SCAN_ENFORCEMENT=false.
Rails.application.config.to_prepare do
  TaxDocumentScanner.configure_from_env! unless Rails.env.test?
end
