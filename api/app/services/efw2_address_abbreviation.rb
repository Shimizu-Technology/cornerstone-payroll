# frozen_string_literal: true

# USPS Publication 28 abbreviations for one EFW2 street line (Location or
# Delivery Address, 22 characters each). SSA Pub 42-007 requires addresses to
# conform to USPS rules and points to Publication 28. Only the e-file output
# is abbreviated; the stored address and every printed form keep it as entered.
#
# The input is an already cleaned (uppercase ASCII) line. Rules, in order:
#   1. Pub 28 standard forms: drop periods (except in a number: 39.2, .5) and commas,
#      PO BOX format (281), secondary unit designators followed by a unit
#      number (Appendix C2), directionals before or after the street name
#      (233), and the street suffix only (234; Appendix C1). Words inside the
#      street name are never abbreviated.
#   2. Only if the line still does not fit: ROUTE/HIGHWAY before a number
#      become RTE/HWY. Pub 28 Appendix F spells these out, but the short forms
#      are the C1 abbreviations and common on Guam ("RTE 16").
# Anything still too long needs the staff-entered "Address for SSA filing".
module Efw2AddressAbbreviation
  extend self

  # Appendix C1: primary suffix name => Postal Service standard abbreviation.
  # Names whose standard form is the name itself (LOOP, PARK, WAY...) are omitted.
  STREET_SUFFIXES = {
    "ALLEY" => "ALY", "AVENUE" => "AVE", "BEACH" => "BCH", "BLUFF" => "BLF", "BOULEVARD" => "BLVD",
    "BRIDGE" => "BRG", "BYPASS" => "BYP", "CANYON" => "CYN", "CAUSEWAY" => "CSWY", "CENTER" => "CTR", "CIRCLE" => "CIR",
    "CLIFF" => "CLF", "CLUB" => "CLB", "COMMON" => "CMN", "CORNER" => "COR", "COURT" => "CT",
    "COURTS" => "CTS", "COVE" => "CV", "CREEK" => "CRK", "CRESCENT" => "CRES", "CROSSING" => "XING",
    "DRIVE" => "DR", "ESTATES" => "ESTS", "EXPRESSWAY" => "EXPY", "FIELD" => "FLD", "FIELDS" => "FLDS",
    "FOREST" => "FRST", "FORK" => "FRK", "FORT" => "FT", "FREEWAY" => "FWY", "GARDENS" => "GDNS",
    "GATEWAY" => "GTWY", "GLEN" => "GLN", "GREEN" => "GRN", "GROVE" => "GRV", "HARBOR" => "HBR",
    "HAVEN" => "HVN", "HEIGHTS" => "HTS", "HIGHWAY" => "HWY", "HILL" => "HL", "HOLLOW" => "HOLW",
    "ISLAND" => "IS", "JUNCTION" => "JCT", "KNOLL" => "KNL", "LAKE" => "LK", "LANDING" => "LNDG",
    "LANE" => "LN", "MANOR" => "MNR", "MEADOWS" => "MDWS", "MOUNT" => "MT", "MOUNTAIN" => "MTN",
    "OVERPASS" => "OPAS", "PARKWAY" => "PKWY", "PLACE" => "PL", "PLAZA" => "PLZ", "POINT" => "PT",
    "RANCH" => "RNCH", "RIDGE" => "RDG", "ROAD" => "RD", "ROUTE" => "RTE", "SHORE" => "SHR",
    "SHORES" => "SHRS", "SPRING" => "SPG", "SPRINGS" => "SPGS", "SQUARE" => "SQ", "STATION" => "STA",
    "STREET" => "ST", "SUMMIT" => "SMT", "TERRACE" => "TER", "TRACE" => "TRCE", "TRAIL" => "TRL",
    "TUNNEL" => "TUNL", "TURNPIKE" => "TPKE", "UNDERPASS" => "UPAS", "VALLEY" => "VLY", "VIADUCT" => "VIA",
    "VIEW" => "VW", "VILLAGE" => "VLG", "VILLE" => "VL", "VISTA" => "VIS"
  }.freeze
  # Appendix C2 designators that require a unit number after them. Designators
  # that need no number (FRONT, REAR, UPPER...) also read as street words, so
  # they are left alone. KEY, LOT, PIER, SLIP, STOP and UNIT are their own
  # abbreviation; they only mark where the street name ends.
  UNIT_DESIGNATORS = {
    "APARTMENT" => "APT", "BUILDING" => "BLDG", "DEPARTMENT" => "DEPT", "FLOOR" => "FL", "HANGAR" => "HNGR",
    "HANGER" => "HNGR", "ROOM" => "RM", "SPACE" => "SPC", "SUITE" => "STE", "TRAILER" => "TRLR",
    "KEY" => "KEY", "LOT" => "LOT", "PIER" => "PIER", "SLIP" => "SLIP", "STOP" => "STOP", "UNIT" => "UNIT"
  }.freeze
  DIRECTIONALS = {
    "NORTH" => "N", "SOUTH" => "S", "EAST" => "E", "WEST" => "W",
    "NORTHEAST" => "NE", "NORTHWEST" => "NW", "SOUTHEAST" => "SE", "SOUTHWEST" => "SW"
  }.freeze
  NUMBERED_ROUTES = { "ROUTE" => "RTE", "HIGHWAY" => "HWY" }.freeze
  UNIT_ABBREVIATIONS = UNIT_DESIGNATORS.values.to_set.freeze
  # Designators that also start Guam street lines ("LOT 5 MARINE CORPS DR", "#123 ...");
  # they mark a unit only after the street has started.
  TRAILING_ONLY_DESIGNATORS = %w[LOT].freeze
  # Already-standard forms count as the same word, so a second pass changes nothing.
  DIRECTIONAL_WORDS = (DIRECTIONALS.keys + DIRECTIONALS.values).to_set.freeze
  # C1 suffixes whose standard abbreviation is the name itself.
  SUFFIXES_KEPT_AS_IS = %w[LOOP MALL PARK PASS PATH PIKE RUN WALK WAY].freeze
  SUFFIX_WORDS = (STREET_SUFFIXES.keys + STREET_SUFFIXES.values + SUFFIXES_KEPT_AS_IS).to_set.freeze
  ROUTE_WORDS = (NUMBERED_ROUTES.keys + NUMBERED_ROUTES.values).to_set.freeze
  ORDINAL = /\A\d+(?:ST|ND|RD|TH)\z/

  # The line unchanged when it fits; otherwise the shortest standard form,
  # which may still be too long. abbreviate(abbreviate(x)) == abbreviate(x).
  def abbreviate(line, width:)
    text = line.to_s
    return text if text.length <= width

    standard = standard_form(text)
    return standard if standard.length <= width

    numbered_routes(standard)
  end

  private

  def standard_form(text)
    # N.W., S. E. and the like are one directional (NW), not two.
    text = text.gsub(/(?<![A-Z0-9])([NS])\. ?([EW])\.?(?=[ ,]|\z)/, '\\1\\2')
    tokens = text.gsub(/\.(?!\d)|(?<=[^\d ,])\./, " ").tr(",", " ").split
    tokens = po_box(tokens)
    unit_start = tokens.each_index.find { |i| unit_designator?(tokens, i) } || tokens.length
    street = abbreviate_street(tokens[0...unit_start])
    units = tokens[unit_start..].each_with_index.map { |token, i| unit_designator?(tokens, unit_start + i) ? UNIT_DESIGNATORS.fetch(token, token) : token }
    (street + units).join(" ")
  end

  # Pub 28 281: "PO BOX ##".
  def po_box(tokens)
    joined = tokens.join(" ")
    match = joined.match(/\A(?:P O|PO|POST OFFICE) BOX(?= |\z)/)
    match ? [ "PO", "BOX", *joined[match.end(0)..].split ] : tokens
  end

  # A designator followed by a unit number, or a "#" unit, ends the street name.
  def unit_designator?(tokens, index)
    token = tokens[index]
    return index.positive? if token.start_with?("#")
    return false if index.zero? && TRAILING_ONLY_DESIGNATORS.include?(token)

    (UNIT_DESIGNATORS.key?(token) || UNIT_ABBREVIATIONS.include?(token)) && unit_number?(tokens[index + 1])
  end

  # A unit number or letter, including a full directional used as the unit
  # letter ("BUILDING WEST"), which stays as entered.
  def unit_number?(token)
    token.present? && (token.match?(/\d/) || token.match?(/\A[A-Z]\z/) || token.start_with?("#") || DIRECTIONALS.fetch(token, "").length == 1)
  end

  # Leading house number tokens ("123", "12B", "#123", "1/2"), never an ordinal street name ("5TH").
  def house_number?(token)
    token.match?(/\d/) && !token.match?(ORDINAL)
  end

  # House number, optional pre-directional, street name, suffix, optional
  # post-directional, optional unit number with no designator. A numbered
  # route ("ROUTE 16", "HIGHWAY 1") is the whole street name: no suffix and
  # no post-directional, and the route word stays for the last-resort step.
  def abbreviate_street(tokens)
    tokens = tokens.dup
    first = tokens.index { |token| !house_number?(token) }
    return tokens if first.nil? || tokens[0, 2] == %w[PO BOX]

    last = tokens.length - 1
    numbered_route = last > first && house_number?(tokens[last]) && ROUTE_WORDS.include?(tokens[last - 1])
    unless numbered_route
      last -= 1 if last > first && house_number?(tokens[last])
      # NORTH SOUTH / EAST WEST: the second word is part of the street name (233.23).
      if last > first && DIRECTIONAL_WORDS.include?(tokens[last]) && !DIRECTIONAL_WORDS.include?(tokens[last - 1])
        tokens[last] = DIRECTIONALS.fetch(tokens[last], tokens[last])
        last -= 1
      end
      # Only the suffix; with two suffix words in a row, only the second (234.2).
      if last > first && SUFFIX_WORDS.include?(tokens[last])
        tokens[last] = STREET_SUFFIXES.fetch(tokens[last], tokens[last])
        last -= 1
      end
    end
    # A directional is the street name itself unless more of the name follows it (233.3).
    tokens[first] = DIRECTIONALS.fetch(tokens[first]) if DIRECTIONALS.key?(tokens[first]) && last > first
    tokens
  end

  def numbered_routes(text)
    tokens = text.split
    tokens.each_with_index.map { |token, i| NUMBERED_ROUTES.key?(token) && tokens[i + 1].to_s.match?(/\A\d/) ? NUMBERED_ROUTES.fetch(token) : token }.join(" ")
  end
end
