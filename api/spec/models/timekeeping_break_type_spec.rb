# frozen_string_literal: true

require "rails_helper"

# W-B1: a company's own break types. Only a meal can be unpaid, whatever its
# length (Dec 26, 2026); the model and tk_break_types_pay_check agree.
RSpec.describe TimekeepingBreakType do
  let(:company) { create(:company) }
  let(:user) { create(:user, company: company, role: "org_admin") }

  def build_type(**attributes)
    described_class.new({ company: company, created_by_user: user, name: "Lunch", kind: "unpaid_meal", paid: false,
      expected_minutes: 30, minimum_unpaid_minutes: 30 }.merge(attributes))
  end

  it "allows an unpaid meal of any length and paid rest or on-duty breaks, and explains the rest in words" do
    expect(build_type).to be_valid
    expect(build_type(name: "Coffee", kind: "paid_rest", paid: true, expected_minutes: 10, minimum_unpaid_minutes: nil)).to be_valid
    expect(build_type(name: "Desk lunch", kind: "on_duty_meal", paid: true, minimum_unpaid_minutes: nil)).to be_valid
    expect(build_type(expected_minutes: 15)).to be_valid
    expect(build_type(expected_minutes: 1)).to be_valid

    unpaid_rest = build_type(kind: "paid_rest", paid: false, minimum_unpaid_minutes: nil)
    expect(unpaid_rest).not_to be_valid
    expect(unpaid_rest.errors[:paid].join).to include("paid work time")
    expect(build_type(built_in_key: "paid_rest")).not_to be_valid
    expect(build_type(name: "x" * 81)).not_to be_valid
    expect(build_type(status: "archived")).not_to be_valid
  end

  it "writes the legacy minimum as 0 for a lunch and blank for a paid break, whatever was sent" do
    lunch = build_type(minimum_unpaid_minutes: 45).tap(&:validate)
    expect(lunch.minimum_unpaid_minutes).to eq(0)
    rest = build_type(name: "Coffee", kind: "paid_rest", paid: true, expected_minutes: 10, minimum_unpaid_minutes: 30).tap(&:validate)
    expect(rest.minimum_unpaid_minutes).to be_nil
    expect(rest).to be_valid
  end

  describe "database checks" do
    def insert!(**attributes)
      ActiveRecord::Base.transaction(requires_new: true) do
        TenantScope.as_system(reason: "W-B1 check spec") do
          described_class.insert_all!([ { company_id: company.id, created_by_user_id: user.id, name: "Lunch", kind: "unpaid_meal",
            paid: false, expected_minutes: 30, minimum_unpaid_minutes: 30 }.merge(attributes) ])
        end
      end
    end

    [
      [ "an unpaid rest break", { kind: "paid_rest", paid: false, minimum_unpaid_minutes: nil }, /tk_break_types_pay_check/ ],
      [ "an unpaid meal without a legacy minimum", { minimum_unpaid_minutes: nil }, /tk_break_types_pay_check/ ],
      [ "a negative legacy minimum", { minimum_unpaid_minutes: -1 }, /tk_break_types_pay_check/ ],
      [ "a paid unpaid_meal", { paid: true }, /tk_break_types_pay_check/ ],
      [ "a paid break with an unpaid minimum", { kind: "paid_rest", paid: true, minimum_unpaid_minutes: 30 }, /tk_break_types_pay_check/ ],
      [ "an unknown kind", { kind: "nap" }, /tk_break_types_kind_check/ ],
      [ "a built-in key for another kind", { built_in_key: "paid_rest" }, /tk_break_types_built_in_check/ ],
      [ "a blank name", { name: "  " }, /tk_break_types_name_check/ ],
      [ "a half-archived row", { status: "archived" }, /tk_break_types_archival_check/ ]
    ].each do |label, attributes, constraint|
      it "refuses #{label}" do
        expect { insert!(**attributes) }.to raise_error(ActiveRecord::StatementInvalid, constraint)
      end
    end

    it "accepts a short lunch with the legacy minimum 0, and an old row with its 30 to 180 minute minimum" do
      expect { insert!(expected_minutes: 15, minimum_unpaid_minutes: 0) }.not_to raise_error
      expect { insert!(name: "Dinner", expected_minutes: 30, minimum_unpaid_minutes: 45) }.not_to raise_error
    end

    it "keeps one active name per company, case-insensitively, but lets an archived name come back" do
      insert!
      expect { insert!(name: " lunch ") }.to raise_error(ActiveRecord::RecordNotUnique)
      TenantScope.as_system(reason: "W-B1 check spec") do
        described_class.where(company_id: company.id).update_all(status: "archived", archived_at: Time.current,
          archived_by_user_id: user.id)
      end
      expect { insert!(name: "Lunch") }.not_to raise_error
    end

    it "makes a break that names a company type carry its label, and refuses a blank label" do
      type = described_class.create!(company: company, created_by_user: user, name: "Lunch", kind: "unpaid_meal", paid: false,
        expected_minutes: 30, minimum_unpaid_minutes: 30)
      unlabeled = TimekeepingBreak.new(company: company, company_break_type: type)
      unlabeled.validate
      expect(unlabeled.errors[:break_type_label]).to be_present
      other = described_class.new(company: create(:company))
      foreign = TimekeepingBreak.new(company: company, company_break_type: other, break_type_label: "Lunch")
      foreign.validate
      expect(foreign.errors[:company_break_type]).to include("must belong to the same company")
      expect(TimekeepingBreak.new(break_type_label: "x" * 81).tap(&:validate).errors[:break_type_label]).to be_present
    end
  end
end
