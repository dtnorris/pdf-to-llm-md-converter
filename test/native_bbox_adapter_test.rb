# frozen_string_literal: true

require "cgi"
require "minitest/autorun"
require_relative "../lib/native_bbox_adapter"

# Qualifies native region ordering without requiring a PDF or Poppler.
class NativeBboxAdapterTest < Minitest::Test
  def setup
    @adapter = PdfToLlmMd::NativeBboxAdapter.new(config: {})
  end

  def test_stacked_bands_read_left_then_right_before_next_band
    specs = stacked_specs
    result = render(specs)

    assert_equal "stacked", result.diagnostics.fetch("native_region_layout")
    refute result.diagnostics.fetch("region_order_review_required")
    assert_order(
      result.markdown,
      [
        "Camel", "Beast of Burden", "Metabolic Reserves", "Stubborn",
        "Deathhawk", "Armor Class 13", "Multiattack", "Beak"
      ]
    )
    assert_equal normalized_alnum(raw_text(specs)).tally,
      normalized_alnum(strip_markers(result.markdown)).tally
  end

  def test_large_internal_gap_without_region_heading_stays_in_stat_block
    specs = stacked_specs
    specs.insert(8, spec("ACTIONS", 309, 140, 12), spec("Action text", 309, 155, 12))
    result = render(specs)

    refute result.diagnostics.fetch("region_order_review_required")
    assert_equal 4, result.diagnostics.fetch("native_region_count")
    assert_order(result.markdown, ["Stubborn", "ACTIONS", "Action text", "Deathhawk"])
  end

  def test_side_by_side_reads_complete_left_column_before_right
    result = render(side_by_side_specs)

    assert_equal "side-by-side", result.diagnostics.fetch("native_region_layout")
    assert result.diagnostics.fetch("region_order_review_required")
    assert_order(
      result.markdown,
      [
        "Snowfox", "Natural Camouflage", "Listen", "Familiar.",
        "Swarm of Insects", "Multitudinous", "Distracting Buzz",
        "Researched Options"
      ]
    )
    assert_includes result.markdown, "role=unclassified-region"
    assert_includes result.markdown, "review=required"
  end

  def test_repeated_label_is_a_separate_caption_candidate
    result = render(caption_specs)
    normalized = strip_markers(result.markdown).gsub(/[[:space:]]+/, " ")

    assert_equal 2, normalized.scan(/Goblin Spinecleaver/i).length
    assert_includes result.markdown, "role=image-caption-candidate"
    tricksy = result.markdown.downcase.index("tricksy warrior")
    caption = result.markdown.index("role=image-caption-candidate")
    underboss = result.markdown.downcase.index("goblin underboss")
    assert tricksy < caption
    assert caption < underboss
    review_reasons = result.diagnostics.fetch("region_order_review_reasons")
    assert(review_reasons.any? { |reason| reason.include?("artwork") })
    assert_order(
      result.markdown,
      ["Strong Grip", "Tricksy Warrior", "Multiattack", "Cowardly Commander", "Goblin Tactics"]
    )
  end

  def test_reversed_xml_input_does_not_change_region_order
    specs = side_by_side_specs
    expected = render(specs).markdown
    actual = render(specs.reverse, raw: raw_text(specs)).markdown

    assert_equal expected, actual
    assert_raises(Minitest::Assertion) do
      assert_order(actual, ["Swarm of Insects", "Snowfox"])
    end
  end

  def test_body_near_footer_is_not_reclassified_as_marginalia
    specs = stacked_specs + [
      spec("Body near footer", 309, 701, 12),
      spec("Chapter footer", 57, 737, 12)
    ]
    result = render(specs)

    refute result.diagnostics.fetch("region_order_review_required")
    assert_equal 5, result.diagnostics.fetch("native_region_count")
    assert_order(result.markdown, ["Beak", "Body near footer", "Chapter footer"])
    assert_equal "marginalia", result.diagnostics.fetch("native_regions").last.fetch("role")
  end

  def test_missing_cr_support_fails_closed
    specs = stacked_specs.reject { |spec| spec[:text].start_with?("CR ") }

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "CR/role/XP-supported"
  end

  def test_missing_role_support_fails_closed
    specs = stacked_specs
    specs[1] = spec("CR 1/2", 216, 70, 12)
    specs[9] = spec("CR 4", 222, 322, 12)

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "CR/role/XP-supported"
  end

  def test_missing_xp_support_fails_closed
    specs = stacked_specs.reject { |spec| spec[:text].match?(/\A\d[\d,]*\s+XP\z/) }

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "CR/role/XP-supported"
  end

  def test_ambiguous_xp_support_fails_closed
    specs = stacked_specs
    specs.insert(3, spec("100 XP", 260, 81.5, 12))

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "CR/role/XP-supported"
  end

  # Retain the primary block and aligned continuation before a separated sidebar.
  def test_single_stat_heading_with_continuation_requires_review
    specs = stacked_specs.select { |item| item[:y] < 300 }
    specs += [spec("Coven Rules", 61, 210, 15), spec("Separate rule.", 61, 230)]
    result = render(specs)

    assert_equal "single-stat-block", result.diagnostics.fetch("native_region_layout")
    assert result.diagnostics.fetch("region_order_review_required")
    assert result.diagnostics.fetch("native_region_coverage_valid")
    assert_equal ["stat-block", "stat-block-continuation-candidate", "unclassified-region"],
      result.diagnostics.fetch("native_regions").map { |region| region.fetch("role") }
    assert_order(result.markdown, ["Camel", "Beast of Burden", "Metabolic Reserves", "Stubborn", "Coven Rules"])
    assert_equal normalized_alnum(raw_text(specs)).tally,
      normalized_alnum(strip_markers(result.markdown)).tally
    assert_equal result.markdown, render(specs.reverse, raw: raw_text(specs)).markdown
  end

  # Left-column prose is not assigned to a right-column stat block.
  def test_single_right_column_heading_keeps_left_prose_separate
    specs = side_by_side_specs.drop(7)
    specs += [spec("Other Lore", 61, 70, 15), spec("Unrelated text.", 61, 90)]
    result = render(specs)
    regions = result.diagnostics.fetch("native_regions")

    assert result.diagnostics.fetch("region_order_review_required")
    assert_equal "right", regions.first.fetch("column")
    assert_equal "stat-block", regions.first.fetch("role")
    refute regions.any? { |region| region.fetch("role") == "stat-block-continuation-candidate" }
    left = regions.select { |region| region.fetch("column") == "left" }
    assert_equal ["unclassified-region"], left.map { |region| region.fetch("role") }
    assert_order(result.markdown, ["Swarm of Insects", "Distracting Buzz", "Other Lore"])
  end

  # An earlier caption is not treated as the beginning of a lower stat block.
  def test_single_lower_heading_keeps_earlier_content_separate
    specs = stacked_specs.select { |item| item[:y] >= 300 }
    specs += [spec("Artwork Note", 309, 65, 15), spec("Separate caption.", 309, 85)]
    result = render(specs)

    assert result.diagnostics.fetch("region_order_review_required")
    assert_order(result.markdown, ["Deathhawk", "Multiattack", "Beak", "Artwork Note"])
    assert_equal ["stat-block", "stat-block-continuation-candidate", "unclassified-region"],
      result.diagnostics.fetch("native_regions").map { |region| region.fetch("role") }
  end

  # A single narrow column needs no companion column, but still requires review.
  def test_single_narrow_column_requires_review
    specs = stacked_specs.select { |item| item[:y] < 300 && item[:x] < 297 }
    result = render(specs)

    assert_equal "single-stat-block", result.diagnostics.fetch("native_region_layout")
    assert result.diagnostics.fetch("region_order_review_required")
    assert_equal ["stat-block"], result.diagnostics.fetch("native_regions").map { |region| region.fetch("role") }
  end

  # Do not admit a single heading accompanied by unmatched CR/XP evidence.
  def test_single_heading_with_extra_cr_support_fails_closed
    specs = stacked_specs.select { |item| item[:y] < 300 }
    specs << spec("CR 4 Support", 220, 410)

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "CR/role/XP-supported"
  end

  # Geometry that crosses the midpoint remains unsafe for the bounded pilot.
  def test_single_cross_column_line_fails_closed
    specs = stacked_specs.select { |item| item[:y] < 300 }
    specs << spec("Span", 285, 150)

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "crosses the independent-column midpoint"
  end

  # Three full-width stacked bands are read in band order, left then right.
  def test_three_stacked_stat_blocks_require_review
    specs = stacked_specs + third_band_specs
    result = render(specs)

    assert_equal "three-stacked", result.diagnostics.fetch("native_region_layout")
    assert_extended_review(result, specs)
    assert_equal [1, 1, 2, 2, 3, 3],
      result.diagnostics.fetch("native_regions").map { |region| region.fetch("band") }
    assert_order(result.markdown, ["Camel", "Stubborn", "Deathhawk", "Beak", "Third Unit", "Third Action"])
    assert_equal result.markdown, render(specs.reverse, raw: raw_text(specs)).markdown
  end

  # A lower band may instead contain two independent, slightly offset headings.
  def test_upper_stacked_block_and_two_lower_columns_require_review
    specs = stacked_specs + [
      spec("Third Unit", 313, 317, 17),
      spec("CR 4 Support", 480, 321, 12),
      spec("200 XP", 505, 332.5, 12),
      spec("Third Armor", 313, 348, 12),
      spec("Third Action", 313, 369, 12)
    ]
    # The existing right-column continuation of the second block becomes
    # independent; no second-block text may remain in that column.
    specs.reject! { |item| ["Multiattack", "Beak"].include?(item[:text]) }
    specs << spec("Second Action", 61, 369, 12)
    result = render(specs)

    assert_equal "upper-stacked-lower-side-by-side", result.diagnostics.fetch("native_region_layout")
    assert_extended_review(result, specs)
    assert_equal [1, 1, 2, 2],
      result.diagnostics.fetch("native_regions").map { |region| region.fetch("band") }
    assert_order(result.markdown, ["Camel", "Stubborn", "Deathhawk", "Second Action", "Third Unit", "Third Action"])
    assert_equal result.markdown, render(specs.reverse, raw: raw_text(specs)).markdown
  end

  # Two same-size aligned title fragments sharing a CR/XP pair render as one name.
  def test_wrapped_title_is_joined_before_cr_and_xp
    specs = wrapped_title_specs
    result = render(specs)

    assert_equal "stacked", result.diagnostics.fetch("native_region_layout")
    assert_extended_review(result, specs)
    assert_includes result.markdown, "Mountain Runner\nCR 1/2 Controller\n100 XP\nLarge Beast"
    assert_equal result.markdown, render(specs.reverse, raw: raw_text(specs)).markdown
  end

  # Separated spanning prose stays unclassified and never enters the stat columns.
  def test_wrapped_title_with_separate_trailing_cross_column_content
    specs = wrapped_title_specs + [
      spec("Separate centered quotation", 245, 410, 12),
      spec("Attribution", 313, 424, 12)
    ]
    result = render(specs)

    assert_extended_review(result, specs)
    assert_order(result.markdown, ["Mountain Runner", "Deathhawk", "Beak", "Separate centered quotation", "Attribution"])
    region = result.diagnostics.fetch("native_regions").last
    assert_equal "unclassified-region", region.fetch("role")
    assert_equal "spanning", region.fetch("column")
    assert_equal 2, region.fetch("line_count")
  end

  # Spanning text inside a stat band must still fail closed.
  def test_wrapped_title_with_cross_column_text_inside_band_fails_closed
    specs = wrapped_title_specs + [spec("Span", 285, 150, 12)]

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "crosses the independent-column midpoint"
  end

  # Different left alignment cannot be silently joined to repair duplicate support.
  def test_ambiguous_wrapped_title_fails_closed
    specs = wrapped_title_specs
    specs[1] = spec("Runner", 75, 79, 17)

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "CR/role/XP-supported"
  end

  # Nearby unrelated words between fragments may not be reordered or discarded.
  def test_wrapped_title_with_interleaved_prose_fails_closed
    specs = wrapped_title_specs + [spec("Unrelated", 61, 73, 12)]

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "Wrapped stat title is split"
  end

  # A third band must contain two geometrically separated columns.
  def test_incomplete_third_band_fails_closed
    specs = stacked_specs + third_band_specs.reject { |item| item[:x] >= 297 }

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "Both independent columns must contain lines"
  end

  # A third heading at an unsupported offset does not establish a layout.
  def test_ambiguous_three_heading_layout_fails_closed
    specs = stacked_specs + third_band_specs.map do |item|
      item[:x] < 297 ? item.merge(x: item[:x] + 10) : item
    end

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "Ambiguous three-stat-heading layout"
  end

  # A long line reaching into the next band invalidates the full-width cut.
  def test_three_stacked_insufficient_band_gap_fails_closed
    specs = stacked_specs + third_band_specs + [spec("Late prose", 309, 583, 12)]

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "Insufficient stacked-band gap"
  end

  # Four headings remain outside this pilot's explicitly bounded layout family.
  def test_four_stat_headings_fail_closed
    specs = stacked_specs + third_band_specs + [
      spec("Fourth Unit", 313, 600, 17),
      spec("CR 4 Support", 480, 605, 12),
      spec("200 XP", 505, 616.5, 12)
    ]

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "CR/role/XP-supported"
  end

  def test_ambiguous_heading_layout_fails_closed
    specs = stacked_specs
    specs[8] = spec("Deathhawk", 313, 318, 17)
    specs[9] = spec("CR 4 Skirmisher", 480, 322, 12)
    specs[10] = spec("1,100 XP", 508, 334.2, 12)

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "Ambiguous stat-heading layout"
  end

  def test_cross_column_line_fails_closed
    specs = side_by_side_specs + [spec("Span", 285, 150, 12)]

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "crosses the independent-column midpoint"
  end

  def test_insufficient_stacked_band_gap_fails_closed
    specs = stacked_specs
    specs[8] = spec("Deathhawk", 61, 140, 17)
    specs[9] = spec("CR 4 Skirmisher", 222, 142, 12)
    specs[10] = spec("1,100 XP", 250, 153.5, 12)
    specs[11] = spec("Armor Class 13", 61, 155, 12)
    specs[12] = spec("Multiattack", 309, 142, 12)
    specs[13] = spec("Beak", 309, 158, 12)

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "Insufficient stacked-band gap"
  end

  def test_raw_bbox_coverage_mismatch_fails_closed
    specs = stacked_specs

    error = assert_raises(PdfToLlmMd::AdapterError) do
      render(specs, raw: "#{raw_text(specs)}\nUnexpected")
    end
    assert_includes error.message, "coverage mismatch"
  end

  def test_out_of_page_geometry_fails_closed
    specs = stacked_specs
    specs[0] = spec("Camel", -1, 65, 17)

    error = assert_raises(PdfToLlmMd::AdapterError) { render(specs) }
    assert_includes error.message, "Invalid native word geometry"
  end

  private

  # Renders synthetic line specifications through the public XHTML entry point.
  def render(specs, raw: nil)
    @adapter.render_xhtml(
      xhtml: xml_page(specs),
      raw_text: raw || raw_text(specs)
    )
  end

  # Returns two stacked stat blocks with distinct left/right content.
  def stacked_specs
    [
      spec("Camel", 61, 65, 17),
      spec("CR 1/2 Controller", 216, 70, 12),
      spec("100 XP", 260, 81.5, 12),
      spec("Large Beast", 61, 82, 12),
      spec("Metabolic Reserves", 309, 70, 12),
      spec("Stubborn", 309, 96, 12),
      spec("Armor Class 11", 61, 100, 12),
      spec("Beast of Burden", 61, 115, 12),
      spec("Deathhawk", 61, 318, 17),
      spec("CR 4 Skirmisher", 222, 322, 12),
      spec("1,100 XP", 250, 334.2, 12),
      spec("Armor Class 13", 61, 335, 12),
      spec("Multiattack", 309, 337, 12),
      spec("Beak", 309, 353, 12)
    ]
  end

  # Provides a third full-width stat band with distinct left/right content.
  def third_band_specs
    [
      spec("Third Unit", 61, 600, 17),
      spec("CR 4 Support", 222, 605, 12),
      spec("200 XP", 246, 616.5, 12),
      spec("Third Armor", 61, 631, 12),
      spec("Third Action", 309, 610, 12),
      spec("Third Ending", 309, 640, 12)
    ]
  end

  # Creates two tall title lines with one shared adjacent CR/XP pair.
  def wrapped_title_specs
    specs = stacked_specs
    specs[0] = spec("Mountain", 61, 65, 17)
    specs[3] = spec("Large Beast", 61, 96, 12)
    specs.insert(1, spec("Runner", 61, 79, 17))
    specs
  end

  # Extended layouts must preserve all text and every non-margin review marker.
  def assert_extended_review(result, specs)
    assert result.diagnostics.fetch("region_order_review_required")
    assert result.diagnostics.fetch("native_region_coverage_valid")
    assert(result.diagnostics.fetch("native_regions").all? { |region| region.fetch("review_reason") })
    assert_equal normalized_alnum(raw_text(specs)).tally,
      normalized_alnum(strip_markers(result.markdown)).tally
    assert_equal raw_text(specs).split.tally, strip_markers(result.markdown).split.tally
    assert_equal specs.length, result.diagnostics.fetch("native_regions").sum { |region| region.fetch("line_count") }
  end

  # Returns independent columns with lower separate regions in both columns.
  def side_by_side_specs
    [
      spec("Snowfox", 61, 65, 17),
      spec("CR 1/4 Ambusher", 211, 70, 12),
      spec("50 XP", 251, 81.5, 12),
      spec("Natural Camouflage", 61, 100, 12),
      spec("Listen", 61, 115, 12),
      spec("Variant:", 65, 200, 14.5),
      spec("Familiar.", 65, 215, 12),
      spec("Swarm of Insects", 313, 65, 17),
      spec("CR 1/2 Soldier", 476, 70, 12),
      spec("100 XP", 508, 81.5, 12),
      spec("Multitudinous", 313, 100, 12),
      spec("Distracting Buzz", 313, 115, 12),
      spec("Researched Options", 317, 200, 14.5),
      spec("Research text", 317, 215, 12)
    ]
  end

  # Returns a repeated two-line caption and a separate right-column tactic.
  def caption_specs
    [
      spec("Goblin Spinecleaver", 61.2, 65, 17),
      spec("CR 1 Brute", 239, 70, 12),
      spec("200 XP", 255, 81.5, 12),
      spec("Strong Grip", 61, 100, 12),
      spec("Tricksy Warrior", 61, 115, 12),
      spec("Goblin Underboss", 313, 65, 17),
      spec("CR 2 Support", 480, 70, 12),
      spec("450 XP", 504, 81.5, 12),
      spec("Multiattack", 313, 100, 12),
      spec("Cowardly Commander", 313, 115, 12),
      spec("Goblin", 67, 495, 12),
      spec("Spinecleaver", 67, 506, 12),
      spec("Goblin Tactics", 317, 578, 14.5),
      spec("Tactics text", 317, 592, 12)
    ]
  end

  # Builds one synthetic line specification.
  def spec(text, x, y, height = 12)
    { text: text, x: x, y: y, height: height }
  end

  # Serializes synthetic lines as Poppler-like XHTML words.
  def xml_page(specs)
    lines = specs.map do |line|
      words = line.fetch(:text).split
      x = line.fetch(:x).to_f
      word_xml = words.map do |word|
        width = word.length * 4.0
        xml = <<~XML
          <word xMin="#{x}" yMin="#{line.fetch(:y)}" xMax="#{x + width}" yMax="#{line.fetch(:y) + line.fetch(:height)}">#{CGI.escapeHTML(word)}</word>
        XML
        x += width + 4.0
        xml
      end.join
      x_max = x - 4.0
      <<~XML
        <line xMin="#{line.fetch(:x)}" yMin="#{line.fetch(:y)}" xMax="#{x_max}" yMax="#{line.fetch(:y) + line.fetch(:height)}">#{word_xml}</line>
      XML
    end.join
    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <doc><page width="594" height="783"><flow><block>#{lines}</block></flow></page></doc>
    XML
  end

  # Returns raw text corresponding to synthetic line specifications.
  def raw_text(specs)
    specs.map { |line| line.fetch(:text) }.join("\n")
  end

  # Removes region comments before independent content comparisons.
  def strip_markers(markdown)
    markdown.gsub(/<!--.*?-->/m, "")
  end

  # Normalizes alphanumeric characters for an independent multiset check.
  def normalized_alnum(text)
    text.to_s.unicode_normalize(:nfkc).downcase.scan(/[[:alnum:]]/)
  end

  # Asserts that every anchor exists and occurs in the requested order.
  def assert_order(markdown, anchors)
    normalized = markdown.downcase
    positions = anchors.map do |anchor|
      index = normalized.index(anchor.downcase)
      refute_nil index, "Missing anchor: #{anchor}"
      index
    end
    assert_equal positions.sort, positions
  end
end
