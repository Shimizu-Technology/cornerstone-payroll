# frozen_string_literal: true

module Books
  # Reuse the individual save rules under one lock. The savepoint makes the
  # batch atomic even when the request already has a tenant transaction.
  module BulkAccountChoices
    RowError = Class.new(StandardError) do
      attr_reader :row, :status, :code

      def initialize(row, error)
        @row = row
        @status = error.is_a?(Write::Conflict) ? :conflict : :unprocessable_entity
        @code = case error
        when AccountChoices::UnavailableAccount then "account_unavailable"
        when Write::Stale then "stale"
        end
        super(error.message)
      end
    end

    module_function

    def save!(user:, company:, choices:)
      raise Write::Invalid, "Choose at least one account before saving." if choices.empty?

      ApplicationRecord.transaction(requires_new: true) do
        Write.call(user: user, company: company) do |actor, locked, switch|
          context = Batch.new(actor, locked, switch, choices)
          choices.map.with_index do |row, index|
            context.save!(row)
          rescue Write::Conflict, Write::Invalid => error
            raise RowError.new(index, error)
          end
        end
      end
    end

    class Batch
      NumberInput = Data.define(:number, :row)

      def initialize(actor, company, switch, choices)
        @actor = actor
        @company = company
        @switch = switch
        @new_accounts = {}
        @numbers = {}
        @used_numbers = Set.new
        @keys = Set.new
        choices.each_with_index do |row, index|
          remember_number(row[:new_account], index)
          remember_number(row[:new_expense_account], index) if row[:treatment] == "employer_contribution"
        end
      end

      def save!(row)
        key = row[:key].to_s
        raise Write::Invalid, "Choose each item only once." unless @keys.add?(key)

        treatment = row[:treatment]
        expense_id = account_id(row[:expense_account_id], row[:new_expense_account]) if treatment == "employer_contribution"
        AccountChoices.save_under_lock!(@actor, @company, @switch, key: key, treatment: treatment,
          account_id: account_id(row[:account_id], row[:new_account]), expense_account_id: expense_id, expected_id: row[:expected_id])
      end

      private

      def account_id(id, new_account)
        return id unless new_account
        raise Write::Invalid, "Pick an account or enter a new one." if id.present?

        identity = identity_for(new_account)
        number = new_account[:number].to_s.strip.presence
        source = @numbers[identity]
        chosen_number = source&.number
        if number && number.downcase != chosen_number&.downcase
          raise Write::Conflict, "Use the same number each time you enter this account."
        end

        (@new_accounts[identity] ||= Accounts.create_under_lock!(@actor, @company, @switch, new_account.merge(number: chosen_number))).id
      rescue Accounts::InvalidNumber, Accounts::TakenNumber => error
        raise RowError.new(source.row, error)
      end

      def identity_for(account)
        [ account[:name].to_s.strip.downcase, account[:account_type] ]
      end

      def remember_number(account, row)
        return unless account

        number = account[:number].to_s.strip.presence
        identity = identity_for(account)
        return if !number || @numbers.key?(identity)

        unless @used_numbers.add?(number.downcase)
          raise RowError.new(row, Accounts::TakenNumber.new(Accounts::TAKEN))
        end

        @numbers[identity] = NumberInput.new(number:, row:)
      end
    end
  end
end
