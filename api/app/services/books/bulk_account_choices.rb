# frozen_string_literal: true

module Books
  # Reuse the individual save rules under one lock. The savepoint makes the
  # batch atomic even when the request already has a tenant transaction.
  module BulkAccountChoices
    RowError = Class.new(StandardError) do
      attr_reader :row, :status

      def initialize(row, error)
        @row = row
        @status = error.is_a?(Write::Conflict) ? :conflict : :unprocessable_entity
        super(error.message)
      end
    end

    module_function

    def save!(user:, company:, choices:)
      raise Write::Invalid, "Choose at least one account before saving." if choices.empty?

      ApplicationRecord.transaction(requires_new: true) do
        Write.call(user: user, company: company) do |actor, locked, switch|
          context = Batch.new(actor, locked, switch)
          choices.map.with_index do |row, index|
            context.save!(row)
          rescue Write::Conflict, Write::Invalid => error
            raise RowError.new(index, error)
          end
        end
      end
    end

    class Batch
      def initialize(actor, company, switch)
        @actor = actor
        @company = company
        @switch = switch
        @new_accounts = {}
        @keys = Set.new
      end

      def save!(row)
        key = row[:key].to_s
        raise Write::Invalid, "Choose each item only once." unless @keys.add?(key)

        AccountChoices.save_under_lock!(@actor, @company, @switch, key: key, treatment: row[:treatment],
          account_id: account_id(row[:account_id], row[:new_account]),
          expense_account_id: account_id(row[:expense_account_id], row[:new_expense_account]), expected_id: row[:expected_id])
      end

      private

      def account_id(id, new_account)
        return id unless new_account
        raise Write::Invalid, "Pick an account or enter a new one." if id.present?

        # The same suggested account can be typed for multiple items in a batch.
        identity = [ new_account[:name].to_s.strip.downcase, new_account[:number].to_s.strip, new_account[:account_type] ]
        (@new_accounts[identity] ||= Accounts.create_under_lock!(@actor, @company, @switch, new_account)).id
      end
    end
  end
end
