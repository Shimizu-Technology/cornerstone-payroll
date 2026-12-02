# frozen_string_literal: true

# W-4 election history is append-only in the database. Specs that reproduce
# legacy rows or clean up committed data lift the row guard for that change
# only; a failure rolls the guard change back with it.
module W4ElectionHistoryHelpers
  def without_w4_election_guard(connection = ActiveRecord::Base.connection)
    connection.transaction(requires_new: true) do
      connection.execute("ALTER TABLE employee_w4_elections DISABLE TRIGGER employee_w4_elections_append_only")
      result = yield
      connection.execute("ALTER TABLE employee_w4_elections ENABLE TRIGGER employee_w4_elections_append_only")
      result
    end
  end
end

RSpec.configure { |config| config.include W4ElectionHistoryHelpers }
