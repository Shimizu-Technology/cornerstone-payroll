# frozen_string_literal: true

# The one place the expected number of Payroll RLS-protected tables is
# pinned. Specs that check the registry compare against this constant, so a
# PR that adds a protected table changes this line (and nothing else) and a
# table added to the database without being registered still fails them.
EXPECTED_PAYROLL_RLS_TABLES = 336 # 333 + CP-1.7 (2: certifying officials, signatures) + CP-2.2 (1: portal mappings)
