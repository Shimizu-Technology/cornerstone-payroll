# frozen_string_literal: true

module Books
  # Saves which account a category or an open question uses. Each save adds a
  # row that replaces the one the person saw, so the old answer stays and a
  # second person's save is refused instead of silently winning. Signed
  # entries hold their own copy and never read these.
  module AccountChoices
    STALE = "Someone else changed this since you opened it. Reload and check it."

    class UnavailableAccount < Write::Invalid; end

    module_function

    def save!(user:, company:, key:, treatment:, account_id:, expense_account_id: nil, expected_id: nil)
      Write.call(user: user, company: company) do |actor, locked, switch|
        save_under_lock!(actor, locked, switch, key:, treatment:, account_id:, expense_account_id:, expected_id:)
      end
    end

    def save_under_lock!(actor, company, switch, key:, treatment:, account_id:, expense_account_id: nil, expected_id: nil)
      key = key.to_s
      treatment = treatment.to_s
      raise Write::Invalid, "That isn't part of a payroll entry." if key.bytesize > ChoiceRules::MAX_KEY_BYTES || key.include?("\0") || !(allowed = ChoiceRules.treatments_for(key))
      raise Write::Invalid, "Choose how to treat this amount." unless allowed.include?(treatment)

      before = BooksAccountChoice.current.find_by(company_id: company.id, choice_key: key)
      raise Write::Conflict, STALE unless before&.id.to_s == expected_id.to_s

      account = find_account!(company, account_id, ChoiceRules::TREATMENTS.fetch(treatment))
      expense = find_account!(company, expense_account_id, ChoiceRules::EXPENSE) if treatment == "employer_contribution"
      choice = add!(company: company, choice_key: key, treatment: treatment, account: account, expense_account: expense,
        replaces_choice: before, chosen_by: actor)
      Write.audit!(actor, company, switch, "books_account_choice#create", choice, subject: Accounts.audit_name(account),
        choice: audit_key(key), before_values: (audit_values(before) if before), after_values: audit_values(choice))
      choice
    end

    def find_account!(company, id, types)
      account = BooksAccount.active.find_by(company_id: company.id, id: id)
      raise UnavailableAccount, "Choose one of this client's active accounts." unless account
      return account if types.nil? || types.include?(account.account_type)

      raise Write::Invalid, "This needs an account of type #{types.join(' or ')}. #{account.name} is #{account.account_type}."
    end

    def add!(**attributes)
      ApplicationRecord.transaction(requires_new: true) { BooksAccountChoice.create!(**attributes) }
    rescue ActiveRecord::RecordNotUnique
      raise Write::Conflict, STALE
    end

    # An open question's key can hold a person's ID and a typed label, such as a
    # court order's. The activity log gets only its kind, and the accounts'
    # IDs and numbers; the choice has the rest.
    def audit_key(key)
      key.start_with?("category:") ? key : key.delete_prefix("contractor:")[/\A[a-z_]+/]
    end

    def audit_values(choice)
      { treatment: choice.treatment, account_id: choice.account_id, account_number: choice.account.number,
        expense_account_id: choice.expense_account_id, expense_account_number: choice.expense_account&.number }.compact
    end

    def json(choice)
      { id: choice.id, key: choice.choice_key, treatment: choice.treatment, account: Accounts.json(choice.account),
        expense_account: (Accounts.json(choice.expense_account) if choice.expense_account),
        chosen_by: choice.chosen_by.name, chosen_at: choice.created_at.iso8601 }
    end
  end
end
