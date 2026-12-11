# How many sections a home has (1 single wide, 2 double, 3 triple) when the
# record does not say.
#
# The Single-Section and Multi-Section links on dealer sites filter on
# vehicles.sections, and 1,250 of production's ~3,000 homes had it blank
# (2026-12-11): feeds and hand entry often give a width or a "Double Wide"
# home type instead. Those homes dropped out of both filters. Rather than
# write a guess into the dealer's own field, the public site reads the
# stated value first and falls back to these rules, in order:
#
#   1. home_type names it: single, double, triple, park model.
#   2. A second or third section's width is recorded (width2, width3).
#   3. The width, in feet: 7 to 18 single, 24 to 36 double, 38 to 48 triple.
#      19 to 23 is left unknown (a 20' wide can be built either way).
#      When width is larger than length the two were swapped on entry
#      ("The Cahaba" was 76 wide, 15 long), so the smaller is used.
#   4. The model number carries width and length ("Aspire DAP1676H32222" is
#      16 x 76) and the square feet agree within 80 to 110% of that box.
#      Without the check the rule is wrong too often: Champion's RM4068A is
#      2,040 sq ft, so 30 wide, not 40.
#
# Anything else stays unknown and appears under neither filter.
# SQL and Ruby below must agree; spec/services/home_sections_spec.rb checks both.
module HomeSections
  MODEL_PATTERN = '(?<![0-9])(1[2-8]|2[0-9]|3[0-6])([3-8][0-9])(?![0-9])'.freeze

  WIDTH_SQL = <<~SQL.squish.freeze
    CASE WHEN COALESCE(vehicles.width, 0) > 0 AND COALESCE(vehicles.length, 0) > 0 AND vehicles.width > vehicles.length
         THEN vehicles.length
         ELSE COALESCE(NULLIF(vehicles.width, 0), NULLIF(vehicles.width1, 0)) END
  SQL

  def self.by_width_sql(width_expr)
    "CASE WHEN (#{width_expr}) BETWEEN 7 AND 18 THEN 1 WHEN (#{width_expr}) BETWEEN 24 AND 36 THEN 2 " \
      "WHEN (#{width_expr}) BETWEEN 38 AND 48 THEN 3 END"
  end

  # The stated count, else the rules above. An expression on vehicles.
  SQL = <<~SQL.squish.freeze
    COALESCE(
      NULLIF(vehicles.sections, 0),
      CASE
        WHEN vehicles.home_type ~* '(single|park model)' THEN 1
        WHEN vehicles.home_type ~* 'double' THEN 2
        WHEN vehicles.home_type ~* 'triple' THEN 3
      END,
      CASE WHEN COALESCE(vehicles.width3, 0) > 0 THEN 3 WHEN COALESCE(vehicles.width2, 0) > 0 THEN 2 END,
      #{by_width_sql(WIDTH_SQL)},
      (SELECT #{by_width_sql('hs_m.w')}
         FROM (SELECT (hs_r.m)[1]::int AS w, (hs_r.m)[2]::int AS l
                 FROM (SELECT regexp_match(vehicles.model, '#{MODEL_PATTERN}') AS m) hs_r) hs_m
        WHERE hs_m.w IS NOT NULL AND COALESCE(vehicles.square_feet, 0) > 0
          AND vehicles.square_feet BETWEEN 0.8 * hs_m.w * hs_m.l AND 1.1 * hs_m.w * hs_m.l)
    )
  SQL

  def self.by_width(width)
    return nil if width.nil?
    return 1 if width.between?(7, 18)
    return 2 if width.between?(24, 36)
    return 3 if width.between?(38, 48)
    nil
  end

  def self.for(vehicle)
    return vehicle.sections if vehicle.sections.to_i.positive?

    case vehicle.home_type.to_s
    when /single|park model/i then return 1
    when /double/i then return 2
    when /triple/i then return 3
    end
    return 3 if vehicle.width3.to_i.positive?
    return 2 if vehicle.width2.to_i.positive?

    w, l = vehicle.width.to_i, vehicle.length.to_i
    width = if w.positive? && l.positive? && w > l then l
            elsif w.positive? then w
            elsif vehicle.width1.to_i.positive? then vehicle.width1.to_i
            end
    guess = by_width(width)
    return guess if guess

    m = vehicle.model.to_s.match(Regexp.new(MODEL_PATTERN))
    sqft = vehicle.square_feet.to_f
    return nil unless m && sqft.positive?
    box = m[1].to_i * m[2].to_i
    sqft.between?(0.8 * box, 1.1 * box) ? by_width(m[1].to_i) : nil
  end
end
