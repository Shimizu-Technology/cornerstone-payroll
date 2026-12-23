# frozen_string_literal: true

require "rails_helper"

# W-B1: a company's own break types. Only a meal of at least 30 minutes can
# be unpaid; the model and tk_break_types_pay_check agree.
RSpec.describe TimekeepingBreakType do
  let(:company) { create(:company) }
  let(:user) { create(:user, company: company, role: "org_admin") }

  def build_type(**attributes)
    described_class.new({ company: company, created_by_user: user, name: "Lunch", kind: "unpaid_meal", paid: false,
      expected_minutes: 30, minimum_unpaid_minutes: 30 }.merge(attributes))
  end

  it "allows an unpaid meal of 30+ minutes and paid rest or on-duty breaks, and explains the rest in words" do
    expect(build_type).to be_valid
    expect(build_type(name: "Coffee", kind: "paid_rest", paid: true, expected_minutes: 10, minimum_unpaid_minutes: nil)).to be_valid
    expect(build_type(name: "Desk lunch", kind: "on_duty_meal", paid: true, minimum_unpaid_minutes: nil)).to be_valid

    short = build_type(minimum_unpaid_minutes: 20)
    expect(short).not_to be_valid
    expect(short.errors[:minimum_unpaid_minutes].join).to include("Federal rules pay any break shorter than 30 minutes")
    unpaid_rest = build_type(kind: "paid_rest", paid: false, minimum_unpaid_minutes: nil)
    expect(unpaid_rest).not_to be_valid
    expect(unpaid_rest.errors[:paid].join).to include("paid work time")
    expect(build_type(expected_minutes: 29)).not_to be_valid
    expect(build_type(built_in_key: "paid_rest")).not_to be_valid
    expect(build_type(name: "x" * 81)).not_to be_valid
    expect(build_type(status: "archived")).not_to be_valid
    expect(build_type.minimum_unpaid_meal_seconds).to eq(1800)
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
      [ "an unpaid meal under 30 minutes", { minimum_unpaid_minutes: 29, expected_minutes: 29 }, /tk_break_types_pay_check/ ],
      [ "a paid unpaid_meal", { paid: true }, /tk_break_types_pay_check/ ],
      [ "a paid break with an unpaid minimum", { kind: "paid_rest", paid: true, minimum_unpaid_minutes: 30 }, /tk_break_types_pay_check/ ],
      [ "a length under the minimum", { expected_minutes: 30, minimum_unpaid_minutes: 45 }, /tk_break_types_pay_check/ ],
      [ "an unknown kind", { kind: "nap" }, /tk_break_types_kind_check/ ],
      [ "a built-in key for another kind", { built_in_key: "paid_rest" }, /tk_break_types_built_in_check/ ],
      [ "a blank name", { name: "  " }, /tk_break_types_name_check/ ],
      [ "a half-archived row", { status: "archived" }, /tk_break_types_archival_check/ ]
    ].each do |label, attributes, constraint|
      it "refuses #{label}" do
        expect { insert!(**attributes) }.to raise_error(ActiveRecord::StatementInvalid, constraint)
      end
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
