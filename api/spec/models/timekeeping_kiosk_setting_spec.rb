# frozen_string_literal: true

require "rails_helper"

RSpec.describe TimekeepingKioskSetting do
  let(:company) { create(:company) }

  def setting(**attributes)
    described_class.new(company: company, identification_mode: "pin_only", **attributes)
  end

  it "defaults the shortest PIN allowed to 6 digits" do
    expect(setting.pin_length).to eq(6)
    expect(described_class::DEFAULT_PIN_LENGTH).to eq(6)
  end

  it "takes a minimum of 4, 5 or 6 digits and nothing else" do
    [ 4, 5, 6 ].each { |length| expect(setting(pin_length: length)).to be_valid, length.to_s }
    [ 3, 7, 8, 0, nil ].each { |length| expect(setting(pin_length: length)).not_to be_valid, length.inspect }
  end

  it "has the same bounds in the database" do
    TenantScope.with_company(company.id) do
      row = described_class.create!(company: company, identification_mode: "pin_only", pin_length: 4)
      expect(row.reload.pin_length).to eq(4)
      [ 3, 7 ].each do |length|
        expect do
          described_class.transaction(requires_new: true) { row.update_columns(pin_length: length) }
        end.to raise_error(ActiveRecord::StatementInvalid, /tk_kiosk_settings_pin_length_check/)
      end
    end
  end
end
