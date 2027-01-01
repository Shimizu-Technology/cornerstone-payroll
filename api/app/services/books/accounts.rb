# frozen_string_literal: true

module Books
  # A client's accounts. Staff add, rename, renumber, retire and restore them.
  module Accounts
    ATTRIBUTES = %i[name number account_type].freeze
    STALE = "This account changed since you opened it. Reload and try again."
    TAKEN = "Another active account already uses that name or number."

    class InvalidNumber < Write::Invalid; end
    class TakenNumber < Write::Conflict; end

    module_function

    def create!(user:, company:, attrs:)
      Write.call(user: user, company: company) do |actor, locked, switch|
        create_under_lock!(actor, locked, switch, attrs)
      end
    end

    def create_under_lock!(actor, company, switch, attrs)
      account = BooksAccount.new(attrs.to_h.symbolize_keys.slice(*ATTRIBUTES).merge(company: company, created_by: actor))
      save!(account)
      Write.audit!(actor, company, switch, "books_account#create", account, subject: audit_name(account),
        after_values: account.slice(:number, :account_type))
      account
    end

    def update!(user:, company:, id:, attrs:, expected_lock_version:)
      attrs = attrs.to_h.symbolize_keys
      Write.call(user: user, company: company) do |actor, locked, switch|
        account = BooksAccount.where(company_id: locked.id).find(id)
        raise Write::Stale, STALE unless expected_lock_version.to_s == account.lock_version.to_s

        account.assign_attributes(attrs.slice(*ATTRIBUTES))
        if attrs.key?(:active)
          retire = ActiveModel::Type::Boolean.new.cast(attrs[:active]) == false
          account.assign_attributes(retired_at: (account.retired_at || Time.current if retire),
            retired_by: (account.retired_by || actor if retire))
        end
        next account unless account.changed?

        save!(account)
        changes = account.saved_changes.slice("number", "account_type", "retired_at")
        Write.audit!(actor, locked, switch, "books_account#update", account, subject: audit_name(account),
          changed_fields: account.saved_changes.keys & %w[name number account_type retired_at], before_values: changes.transform_values(&:first), after_values: changes.transform_values(&:last))
        account
      end
    end

    def save!(account)
      ApplicationRecord.transaction(requires_new: true) { account.save! }
    rescue ActiveRecord::RecordInvalid => error
      errors = error.record.errors
      exception = errors.attribute_names == [ :number ] ? InvalidNumber : Write::Invalid
      raise exception, errors.full_messages.to_sentence
    rescue ActiveRecord::RecordNotUnique => error
      constraint = error.cause.result.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME) if error.cause.is_a?(PG::UniqueViolation)
      exception = constraint == "idx_books_accounts_active_number" ? TakenNumber : Write::Conflict
      raise exception, TAKEN
    end

    # An account can be named after a person ("Employee advances:..."), so the
    # activity log never gets a name, only that it changed.
    def audit_name(account)
      [ "Account ID #{account.id}", ("number #{account.number}" if account.number) ].compact.join(", ")
    end

    def json(account)
      { id: account.id, name: account.name, number: account.number, account_type: account.account_type,
        active: !account.retired?, lock_version: account.lock_version }
    end
  end
end
