# frozen_string_literal: true

module W4EditionSpecHelpers
  def register_2027_w4_edition!
    # Exercise the release path while the IRS draft stays out of the real registry.
    W4FormEdition.for(2027) || W4FormEdition::EDITION_2027.tap do |edition|
      stub_const("W4FormEdition::EDITIONS", W4FormEdition::EDITIONS.merge(2027 => edition).freeze)
    end
  end
end

RSpec.configure { |config| config.include W4EditionSpecHelpers }
