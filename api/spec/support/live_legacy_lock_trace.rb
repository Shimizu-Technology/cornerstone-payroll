# frozen_string_literal: true

# The tables a block row-locks, in the order it locks them (p4.02, #893), to
# check that live late legacy work takes Organization, then Company, before
# its own row locks and before it reads the period ownership fence.
module LiveLegacyLockTrace
  LOCK_CLAUSE = /\bFOR (?:KEY SHARE|SHARE|NO KEY UPDATE|UPDATE)\b/

  def row_lock_trace(&block)
    trace = []
    capture = lambda do |*, payload|
      sql = payload[:sql].to_s
      next unless sql.match?(LOCK_CLAUSE)

      table = sql[/FROM\s+"?([a-z_]+)"?/i, 1]
      trace << table if table
    end
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record", &block)
    trace
  end

  # Organization is locked before Company, Company before every later table,
  # and the fence is read after Company.
  def expect_company_locked_first(trace, *later)
    company = trace.index("companies")
    expect(company).not_to be_nil, trace.inspect
    organization = trace.index("organizations")
    expect(organization).not_to be_nil, trace.inspect
    expect(organization).to be < company, trace.inspect
    later.each do |table|
      expect(trace.index(table)).not_to be_nil, "#{table} not locked in #{trace.inspect}"
      expect(trace.index(table)).to be > company, trace.inspect
    end
    fence = trace.rindex("timekeeping_period_ownership_fences")
    expect(fence).not_to be_nil, trace.inspect
    expect(fence).to be > company, trace.inspect
  end
end
