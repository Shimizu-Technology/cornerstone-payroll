# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxReturns::PreparerPacketOrder do
  let(:base_time) { Time.zone.parse("2026-12-01 09:00") }

  def doc(id, category, filename, description: nil, minutes: 0)
    TaxReturnDocument.new(id: id, category: category, filename: filename, description: description,
      created_at: base_time + minutes.minutes)
  end

  it "maps the vault's categories to packet groups, text only refining loose categories" do
    expect(described_class.group_key(doc(1, "id", "passport.jpg"))).to eq("id")
    expect(described_class.group_key(doc(2, "w2", "pay stub.pdf"))).to eq("wages")
    expect(described_class.group_key(doc(3, "1099", "bank form.pdf"))).to eq("1099")
    expect(described_class.group_key(doc(4, "other", "1098 mortgage interest.pdf"))).to eq("1098")
    expect(described_class.group_key(doc(5, "supporting_statement", "Form 1095-A marketplace.pdf"))).to eq("1095")
    expect(described_class.group_key(doc(6, "other", "scan.pdf", description: "W-2GU from Sample Hotel"))).to eq("wages")
    expect(described_class.group_key(doc(7, "organizer", "SSA-1099 benefits.pdf"))).to eq("1099")
    expect(described_class.group_key(doc(8, "prior_return", "2025 1040 with 1099 schedules.pdf"))).to eq("prior_return")
    expect(described_class.group_key(doc(9, "tax_notice", "letter.pdf"))).to eq("other")
    expect(described_class.group_key(doc(10, "id", "W-2 photo.jpg"))).to eq("id")
    expect(described_class.group_key(doc(11, "mystery", "x.pdf"))).to eq("other")
    expect(described_class.group_key(doc(12, "1099_int", "scan.pdf"))).to eq("1099")
    expect(described_class.group_key(doc(13, "1099_div", "W-2 letter.pdf"))).to eq("1099")
  end

  it "reads a 1099's type from its name or description" do
    expect(described_class.form_1099_type(doc(1, "1099", "1099-INT Sample Bank.pdf"))).to eq("INT")
    expect(described_class.form_1099_type(doc(2, "1099", "1099_div.pdf"))).to eq("DIV")
    expect(described_class.form_1099_type(doc(3, "1099", "form.pdf", description: "1099-NEC contract work"))).to eq("NEC")
    expect(described_class.form_1099_type(doc(4, "1099", "SSA-1099.pdf"))).to eq("SSA")
    expect(described_class.form_1099_type(doc(5, "1099", "1099-Bank statement.pdf"))).to be_nil
    expect(described_class.form_1099_type(doc(6, "1099", "brokerage.pdf"))).to be_nil
    expect(described_class.form_1099_type(doc(7, "1099", "1099.pdf", description: "1099-INT Sample Bank"))).to eq("INT")
    expect(described_class.form_1099_type(doc(8, "1099_int", "photo.jpg"))).to eq("INT")
    expect(described_class.form_1099_type(doc(9, "1099_div", "1099-B.pdf"))).to eq("DIV")
  end

  it "sorts IDs, wages, 1099s by type, 1098s, 1095s, prior-year, then other, oldest first in a group, without drafts" do
    documents = [
      doc(1, "other", "receipt.pdf", minutes: 1),
      doc(2, "1099", "1099-INT bank.pdf", minutes: 2),
      doc(3, "final_return", "final.pdf", minutes: 3),
      doc(4, "w2", "w2 second.pdf", minutes: 9),
      doc(5, "prior_return", "2025 return.pdf", minutes: 4),
      doc(6, "1099", "1099-NEC client.pdf", minutes: 8),
      doc(7, "id", "license.jpg", minutes: 10),
      doc(8, "other", "1098-T tuition.pdf", minutes: 5),
      doc(9, "w2", "w2 first.pdf", minutes: 6),
      doc(10, "other", "1095-C employer.pdf", minutes: 7),
      doc(11, "1099", "untyped 1099.pdf", minutes: 0),
      doc(12, "draft_return", "draft.pdf", minutes: 0)
    ]

    expect(described_class.sort(documents).map(&:id)).to eq([ 7, 9, 4, 6, 2, 11, 8, 10, 5, 1 ])
  end
end
