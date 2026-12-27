# frozen_string_literal: true

require "rails_helper"

RSpec.describe W9CeremonyVersion do
  include W9SpecHelpers

  let(:company) { create(:company) }

  it "opens for a real company only with an approval plus DRT's confirmation or an in-house position" do
    no_position = { in_house_position_at: nil, in_house_position_reference: nil }
    expect(described_class.ensure_draft!.usable_for_company?(company)).to be(false)
    expect(create_in_house_w9_ceremony!(**no_position).usable_for_company?(company)).to be(false)
    expect(create_in_house_w9_ceremony!(status: "draft", approved_at: nil, approval_reference: nil).usable_for_company?(company)).to be(false)

    in_house = create_in_house_w9_ceremony!
    expect(in_house).to have_attributes(in_house_position?: true, drt_confirmed?: false)
    expect(in_house.usable_for_company?(company)).to be(true)
    expect(create_approved_w9_ceremony!.usable_for_company?(company)).to be(true)
  end

  it "uses DRT-confirmed wording, then in-house, then any approved, then the latest" do
    draft = described_class.ensure_draft!
    expect(described_class.current).to eq(draft)

    confirmed = create_approved_w9_ceremony!
    in_house = create_in_house_w9_ceremony!
    create_in_house_w9_ceremony!(in_house_position_at: nil, in_house_position_reference: nil)
    expect(described_class.current).to eq(confirmed)

    expect(described_class.where.not(id: confirmed.id).scoping { described_class.current }).to eq(in_house)
  end

  it "prefers any approved wording to a newer draft" do
    approved = create_in_house_w9_ceremony!(in_house_position_at: nil, in_house_position_reference: nil)
    create_in_house_w9_ceremony!(status: "draft", approved_at: nil, approval_reference: nil,
      in_house_position_at: nil, in_house_position_reference: nil)
    expect(described_class.current).to eq(approved)
  end

  it "records the position's time and reference together, in the model and the database" do
    expect { create_in_house_w9_ceremony!(in_house_position_reference: nil) }.to raise_error(ActiveRecord::RecordInvalid, /recorded together/)
    row = described_class.new(create_in_house_w9_ceremony!.attributes.except("id").merge("version" => "unpaired", "in_house_position_reference" => " "))
    expect { described_class.transaction(requires_new: true) { row.save!(validate: false) } }
      .to raise_error(ActiveRecord::StatementInvalid, /w9_ceremony_in_house_check/)
  end

  it "answers usable_now_for? as ensure_draft! then usable_for_company? would, without writing a row" do
    demo = create(:company, demo: true)
    expect { expect(described_class.usable_now_for?(demo)).to be(true) }.not_to change(described_class, :count).from(0)
    expect(described_class.usable_now_for?(company)).to be(false)
    expect(described_class.count).to eq(0)

    described_class.ensure_draft!
    expect([ described_class.usable_now_for?(demo), described_class.usable_now_for?(company) ]).to eq([ true, false ])
    create_approved_w9_ceremony!
    expect { expect(described_class.usable_now_for?(company)).to be(true) }.not_to change(described_class, :count)
  end
end
