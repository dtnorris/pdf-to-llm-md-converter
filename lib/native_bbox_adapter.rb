# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rexml/document"
require "rexml/xpath"
require_relative "docling_adapter"
require_relative "extraction_result"

module PdfToLlmMd
  # Orders supported stat blocks from native Poppler word geometry without OCR.
  # Ambiguous geometry or content coverage raises AdapterError; uncertain
  # semantic region roles are returned with review-required diagnostics.
  class NativeBboxAdapter
    HEADING_HEIGHT_RATIO = 1.30
    HEADING_X_TOLERANCE = 2.0
    HEADING_Y_TOLERANCE = 2.0
    MINIMUM_COLUMN_GAP = 12.0
    MINIMUM_BAND_GAP = 20.0
    MINIMUM_REGION_GAP = 20.0
    FOOTER_BAND_RATIO = 0.08
    CR_ROLE_PATTERN = /\ACR\s+\d+(?:\/\d+)?\s+(?!\d[\d,]*\s+XP\z)\S/i
    XP_PATTERN = /\A\d[\d,]*\s+XP\z/i

    # A native word and its top-left-origin PDF bounding box.
    Word = Data.define(:text, :x_min, :y_min, :x_max, :y_max)

    # A Poppler line containing words in their original within-line order.
    Line = Data.define(
      :words, :xml_index, :x_min, :y_min, :x_max, :y_max
    ) do
      def text
        words.map(&:text).join(" ")
      end

      def height
        y_max - y_min
      end
    end

    def initialize(config:)
      @config = config
    end

    # Returns only Markdown for the converter's simple adapter contract.
    def convert(input:, output_dir:)
      convert_with_metadata(input: input, output_dir: output_dir).markdown
    end

    # Extracts one isolated PDF page and returns Markdown plus auditable diagnostics.
    # Raises AdapterError when Poppler fails or the page is unsafe to order.
    def convert_with_metadata(input:, output_dir:)
      extract_and_render(input: input, output_dir: output_dir)
    end

    # Extracts a positive physical page directly from the original PDF.
    # Returns the ordinary ExtractionResult, recording the requested source page.
    # Invalid page numbers raise ArgumentError; extraction and coverage errors propagate.
    def convert_page_with_metadata(input:, page:, output_dir:)
      unless page.is_a?(Integer) && page.positive?
        raise ArgumentError, "PDF page must be a positive integer"
      end

      extract_and_render(input: input, output_dir: output_dir, page: page)
    end

    # Orders preserved bbox XHTML and verifies it against native raw text.
    # This entry point keeps synthetic qualification independent of Poppler.
    def render_xhtml(xhtml:, raw_text:)
      page_width, page_height, lines = parse_lines(xhtml)
      raw_characters, bbox_characters = assert_coverage!(raw_text, lines)
      body_lines, footer_lines = lines.partition do |line|
        line.y_min < page_height * (1.0 - FOOTER_BAND_RATIO)
      end
      headings, wrapped_titles = stat_headings(body_lines, page_width)
      layout = layout_for(headings)
      trailing_lines = []
      if !wrapped_titles.empty? && layout.fetch(:type) == "stacked"
        body_lines, trailing_lines = split_trailing_cross_column_region(body_lines, headings, page_width)
      end
      regions = build_regions(
        body_lines,
        footer_lines,
        headings,
        layout,
        page_width,
        trailing_lines
      )
      assert_region_coverage!(lines, regions)
      if headings.length == 3 || !wrapped_titles.empty?
        regions.each do |region|
          next if region[:role] == "marginalia"

          region[:review_reason] ||= "Extended stat-block layout or wrapped heading requires semantic review"
        end
      end
      markdown = render_regions(regions, layout, wrapped_titles)
      review_reasons = regions.filter_map { |region| region[:review_reason] }
      diagnostics = {
        "source_native_characters" => raw_characters,
        "source_native_words" => lines.sum { |line| line.words.length },
        "native_bbox_characters" => bbox_characters,
        "raw_bbox_character_multiset_match" => true,
        "native_region_coverage_valid" => true,
        "native_region_layout" => layout.fetch(:type),
        "native_region_count" => regions.length,
        "native_regions" => regions.map { |region| region_summary(region) },
        "region_order_review_required" => !review_reasons.empty?,
        "region_order_review_reasons" => review_reasons,
        "selection_reason" => "opt_in_native_bbox"
      }.freeze

      ExtractionResult.new(
        markdown: markdown,
        backend: "native-bbox",
        diagnostics: diagnostics
      )
    end

    private

    # Renders one isolated or explicitly selected source page and writes diagnostics.
    # Extraction, unsafe geometry, coverage and I/O errors propagate.
    def extract_and_render(input:, output_dir:, page: nil)
      xhtml, raw_text = extract_native_text(input, page: page)
      result = render_xhtml(xhtml: xhtml, raw_text: raw_text)
      if page
        result = ExtractionResult.new(
          markdown: result.markdown,
          backend: result.backend,
          diagnostics: result.diagnostics.merge("native_source_pdf_page" => page).freeze
        )
      end
      FileUtils.mkdir_p(output_dir)
      File.write(
        File.join(output_dir, "native-bbox-diagnostics.json"),
        JSON.pretty_generate(result.diagnostics) + "\n"
      )
      result
    end

    # Runs both Poppler extractors against the same single physical page.
    # Without a page range the input must already contain one page.
    def extract_native_text(input, page: nil)
      path = File.expand_path(input)
      page_args = page ? ["-f", page.to_s, "-l", page.to_s] : []
      xhtml, bbox_error, bbox_status = Open3.capture3(
        "pdftotext", *page_args, "-bbox-layout", "-cropbox", "-enc", "UTF-8", path, "-"
      )
      raw_text, raw_error, raw_status = Open3.capture3(
        "pdftotext", *page_args, "-raw", "-enc", "UTF-8", path, "-"
      )
      unless bbox_status.success? && raw_status.success? &&
          !xhtml.empty? && !raw_text.empty?
        raise AdapterError,
              "Native bbox extraction failed (bbox=#{bbox_status.exitstatus}, " \
              "raw=#{raw_status.exitstatus}): #{bbox_error.strip} #{raw_error.strip}"
      end

      [xhtml, raw_text]
    rescue Errno::ENOENT => e
      raise AdapterError, "Unable to start pdftotext: #{e.message}"
    end

    # Parses one page and validates every line/word bounding box.
    def parse_lines(xhtml)
      document = REXML::Document.new(xhtml)
      pages = REXML::XPath.match(document, "//*[local-name()='page']")
      raise AdapterError, "Expected exactly one bbox page" unless pages.length == 1

      page = pages.first
      page_width = positive_coordinate(page.attributes["width"], "page width")
      page_height = positive_coordinate(page.attributes["height"], "page height")
      line_nodes = REXML::XPath.match(page, ".//*[local-name()='line']")
      raise AdapterError, "Native bbox page has no lines" if line_nodes.empty?

      lines = line_nodes.each_with_index.map do |node, index|
        build_line(node, index, page_width, page_height)
      end
      [page_width, page_height, lines]
    rescue REXML::ParseException, ArgumentError, TypeError => e
      raise AdapterError, "Invalid native bbox XHTML: #{e.message}"
    end

    # Builds one line from its words and rejects empty or out-of-page geometry.
    def build_line(node, index, page_width, page_height)
      word_nodes = REXML::XPath.match(node, ".//*[local-name()='word']")
      raise AdapterError, "Native bbox line #{index + 1} has no words" if word_nodes.empty?

      words = word_nodes.map do |word_node|
        text = word_node.text.to_s.strip
        raise AdapterError, "Native bbox line #{index + 1} has an empty word" if text.empty?

        word = Word.new(
          text: text,
          x_min: coordinate(word_node.attributes["xMin"], "xMin"),
          y_min: coordinate(word_node.attributes["yMin"], "yMin"),
          x_max: coordinate(word_node.attributes["xMax"], "xMax"),
          y_max: coordinate(word_node.attributes["yMax"], "yMax")
        )
        validate_word_geometry!(word, page_width, page_height)
        word
      end

      Line.new(
        words: words.freeze,
        xml_index: index,
        x_min: words.map(&:x_min).min,
        y_min: words.map(&:y_min).min,
        x_max: words.map(&:x_max).max,
        y_max: words.map(&:y_max).max
      )
    end

    # Rejects inverted, non-finite, or out-of-page word coordinates.
    def validate_word_geometry!(word, page_width, page_height)
      valid = word.x_min >= 0.0 && word.y_min >= 0.0 &&
        word.x_max <= page_width + 0.01 && word.y_max <= page_height + 0.01 &&
        word.x_max > word.x_min && word.y_max > word.y_min
      return if valid

      raise AdapterError, "Invalid native word geometry for #{word.text.inspect}"
    end

    # Converts a required finite coordinate or raises AdapterError.
    def coordinate(value, label)
      number = Float(value)
      raise AdapterError, "Non-finite #{label}" unless number.finite?

      number
    rescue ArgumentError, TypeError
      raise AdapterError, "Invalid #{label}: #{value.inspect}"
    end

    # Converts a required positive page dimension or raises AdapterError.
    def positive_coordinate(value, label)
      number = coordinate(value, label)
      raise AdapterError, "#{label} must be positive" unless number.positive?

      number
    end

    # Requires identical raw/bbox Unicode alphanumeric character multisets.
    def assert_coverage!(raw_text, lines)
      raw_characters = normalized_alnum(raw_text)
      bbox_characters = normalized_alnum(lines.map(&:text).join("\n"))
      return [raw_characters.length, bbox_characters.length] if raw_characters.tally == bbox_characters.tally

      raise AdapterError, "Native raw/bbox character coverage mismatch"
    end

    # Requires every input line and word to survive segmentation exactly once.
    def assert_region_coverage!(input_lines, regions)
      output_lines = regions.flat_map { |region| region.fetch(:lines) }
      input_ids = input_lines.map(&:xml_index).sort
      output_ids = output_lines.map(&:xml_index).sort
      raise AdapterError, "Native region line coverage mismatch" unless input_ids == output_ids

      input_words = input_lines.flat_map(&:words).map(&:text).tally
      output_words = output_lines.flat_map(&:words).map(&:text).tally
      return if input_words == output_words

      raise AdapterError, "Native region word coverage mismatch"
    end

    # Normalizes characters for coverage comparison without changing output.
    def normalized_alnum(text)
      text.to_s.unicode_normalize(:nfkc).downcase.scan(/[[:alnum:]]/)
    end

    # Finds up to three tall headings with unique CR/role/XP support.
    # Returns the original heading lines and a map of verified wrapped title
    # fragments; original line identities and words remain intact for coverage.
    def stat_headings(lines, page_width)
      heights = lines.map(&:height).sort
      raise AdapterError, "Native bbox page has no body lines" if heights.empty?

      median_height = heights[(heights.length - 1) / 2]
      candidates = lines.select do |line|
        line.height >= median_height * HEADING_HEIGHT_RATIO
      end
      cr_lines = lines.select { |line| line.text.match?(CR_ROLE_PATTERN) }
      xp_lines = lines.select { |line| line.text.match?(XP_PATTERN) }
      supports = candidates.to_h do |candidate|
        pairs = cr_lines.filter_map do |cr_line|
          next unless cr_support?(candidate, cr_line, page_width)
          xp_line = supporting_xp_line(cr_line, xp_lines)
          [cr_line, xp_line] if xp_line
        end
        [candidate, pairs]
      end
      candidates = supports.select { |_candidate, pairs| pairs.length == 1 }.keys
      groups = candidates.group_by { |heading| supports.fetch(heading).first }
      headings = []
      wrapped_titles = {}
      groups.each do |pair, fragments|
        if fragments.one?
          headings << fragments.first
        elsif wrapped_title?(fragments, pair)
          first, second = fragments.sort_by(&:y_min)
          headings << first
          wrapped_titles[first] = second
        end
      end
      count = headings.length
      extended = count == 3 || !wrapped_titles.empty?
      return [headings, wrapped_titles] if (1..3).cover?(count) &&
        groups.length == count && cr_lines.length == count && xp_lines.length == count &&
        groups.keys.map(&:first).uniq.length == count && groups.keys.map(&:last).uniq.length == count &&
        (!extended || supports.values.none? { |pairs| pairs.length > 1 })

      raise AdapterError,
            "Expected one to three uniquely CR/role/XP-supported stat headings; " \
            "found #{candidates.length} heading candidates, #{cr_lines.length} CR/role lines, " \
            "and #{xp_lines.length} XP lines"
    end

    # Two fragments may share one CR/XP pair only when they form a tightly
    # spaced, left-aligned, equal-height title. Other duplicate support fails closed.
    def wrapped_title?(fragments, pair)
      return false unless fragments.length == 2

      first, second = fragments.sort_by(&:y_min)
      cr_line, xp_line = pair
      step = second.y_min - first.y_min
      (first.x_min - second.x_min).abs <= HEADING_X_TOLERANCE &&
        (first.height - second.height).abs <= HEADING_Y_TOLERANCE &&
        step >= first.height * 0.65 && second.y_min <= first.y_max + HEADING_Y_TOLERANCE &&
        first.y_min <= cr_line.y_min && cr_line.y_min < second.y_min &&
        second.y_min <= xp_line.y_max
    end

    # Tests vertical overlap and bounded rightward CR support for a heading.
    def cr_support?(heading, cr_line, page_width)
      return false unless cr_line.x_min >= heading.x_max
      return false unless cr_line.x_min - heading.x_max <= page_width * 0.45

      heading.y_min <= cr_line.y_max + 1.0 &&
        cr_line.y_min <= heading.y_max + 1.0
    end

    # Returns the unique right-aligned XP line immediately below a CR line.
    def supporting_xp_line(cr_line, xp_lines)
      matches = xp_lines.select do |xp_line|
        (xp_line.x_max - cr_line.x_max).abs <= HEADING_X_TOLERANCE &&
          xp_line.y_min >= cr_line.y_max - 1.0 &&
          xp_line.y_min - cr_line.y_max <= cr_line.height
      end
      matches.first if matches.length == 1
    end

    # Classifies single, stacked, independent-column, and bounded three-heading layouts.
    def layout_for(headings)
      return { type: "single-stat-block", first: headings.first } if headings.one?

      by_vertical_position = headings.sort_by { |line| [line.y_min, line.x_min] }
      first, second = by_vertical_position
      return three_heading_layout(by_vertical_position) if headings.length == 3

      if (first.y_min - second.y_min).abs <= HEADING_Y_TOLERANCE &&
          (first.x_max < second.x_min || second.x_max < first.x_min)
        left, right = headings.sort_by(&:x_min)
        return { type: "side-by-side", first: left, second: right }
      end

      if (first.x_min - second.x_min).abs <= HEADING_X_TOLERANCE &&
          first.y_max < second.y_min
        return { type: "stacked", first: first, second: second }
      end

      raise AdapterError, "Ambiguous stat-heading layout"
    end

    # Classifies three headings as three aligned bands or an upper band followed
    # by two independent lower columns. Other arrangements are not qualified.
    def three_heading_layout(headings)
      first, second, third = headings
      positions = headings.map(&:x_min)
      if positions.max - positions.min <= HEADING_X_TOLERANCE &&
          first.y_max < second.y_min && second.y_max < third.y_min
        return { type: "three-stacked", bands: headings.map { |heading| [heading] } }
      end

      left, right = [second, third].sort_by(&:x_min)
      if first.y_max < [left.y_min, right.y_min].min &&
          (first.x_min - left.x_min).abs <= HEADING_X_TOLERANCE &&
          (left.y_min - right.y_min).abs <= HEADING_Y_TOLERANCE && left.x_max < right.x_min
        return { type: "upper-stacked-lower-side-by-side", bands: [[first], [left, right]] }
      end

      raise AdapterError, "Ambiguous three-stat-heading layout"
    end

    # Builds ordered stat, separate, caption-candidate, and margin regions.
    def build_regions(body_lines, footer_lines, headings, layout, page_width, trailing_lines)
      regions = case layout.fetch(:type)
      when "single-stat-block"
        single_stat_regions(body_lines, headings, layout.fetch(:first), page_width)
      when "stacked", "three-stacked", "upper-stacked-lower-side-by-side"
        stacked_regions(body_lines, headings, layout, page_width)
      else
        side_by_side_regions(body_lines, headings, layout, page_width)
      end
      unless trailing_lines.empty?
        regions << {
          lines: trailing_lines.sort_by { |line| [line.y_min, line.x_min, line.xml_index] },
          role: "unclassified-region",
          band: regions.map { |region| region.fetch(:band) }.max + 1,
          column: "spanning",
          review_reason: "Separate cross-column trailing content requires semantic review"
        }
      end
      regions.concat(margin_regions(footer_lines))
      regions
    end

    # Proposes a single stat block and possible continuation before separate prose.
    # The heading and every input line must remain covered. All single-block
    # layouts require semantic review; geometry alone cannot prove ownership.
    # Rejects midpoint-crossing lines and insufficient independent-column gaps.
    def single_stat_regions(lines, headings, heading, page_width)
      midpoint = page_width / 2.0
      left, right = lines.partition { |line| line.x_max <= midpoint }
      if right.any? { |line| line.x_min < midpoint }
        raise AdapterError, "A line crosses the independent-column midpoint"
      end
      left, right = vertical_columns(lines, page_width) unless left.empty? || right.empty?

      left_heading = left.include?(heading)
      primary, other = left_heading ? [left, right] : [right, left]
      primary_name, other_name = left_heading ? ["left", "right"] : ["right", "left"]
      # Leave room for the nearby CR/XP metadata while isolating earlier prose.
      cut = heading.y_min - heading.height
      primary_before, primary_body = primary.partition { |line| line.y_min < cut }
      other_before, other_body = other.partition { |line| line.y_min < cut }

      primary_segments = single_segments(primary_body, headings)
      main = primary_segments.shift
      unless main && main.include?(heading)
        raise AdapterError, "Single stat heading is outside its expected region"
      end

      regions = [single_review_region(
        main, "stat-block", primary_name,
        "Single stat-block layout requires semantic review"
      )]
      other_segments = single_segments(other_body, headings)
      # A natural left-to-right continuation must start near the same vertical
      # band. Content left of a right-column heading is not a continuation.
      if left_heading && !other_segments.empty? &&
          other_segments.first.first.y_min <= heading.y_min + 2 * heading.height
        regions << single_review_region(
          other_segments.shift, "stat-block-continuation-candidate", other_name,
          "Single stat-block continuation requires semantic review"
        )
      end

      [
        [single_segments(primary_before, headings) + primary_segments, primary_name],
        [single_segments(other_before, headings) + other_segments, other_name]
      ].each do |segments, column|
        segments.each do |segment|
          regions << single_review_region(
            segment, "unclassified-region", column,
            "Separate single stat-block page content requires semantic review"
          )
        end
      end
      regions
    end

    # Split large gaps at heading-like boundaries, including tall sidebars;
    # ordinary gaps within a stat block stay joined. Empty columns yield no regions.
    def single_segments(lines, headings)
      return [] if lines.empty?

      candidates = segment_column(lines)
      typical_height = median_height(lines)
      candidates.drop(1).each_with_object([candidates.first]) do |segment, merged|
        if caption_candidate?(segment, headings) || segment.first.height >= typical_height * 1.15
          merged << segment
        else
          merged[-1] = merged[-1] + segment
        end
      end
    end

    # Construct a region with an explicit review reason for the existing receipt
    # validator. No single-block region is automatically qualified for adoption.
    def single_review_region(lines, role, column, reason)
      { lines: lines, role: role, band: 1, column: column, review_reason: reason }
    end

    # Orders horizontal bands, then left/right columns within each band.
    def stacked_regions(lines, headings, layout, page_width)
      groups = layout.fetch(:bands) { [[layout.fetch(:first)], [layout.fetch(:second)]] }
      bands = horizontal_bands(lines, groups)
      bands.zip(groups).each_with_index.flat_map do |(band_lines, band_headings), index|
        raise AdapterError, "Stat heading is outside its expected band" unless
          band_headings.all? { |heading| band_lines.include?(heading) }

        left, right = vertical_columns(band_lines, page_width)
        left_headings = band_headings.select { |heading| left.include?(heading) }
        right_headings = band_headings.select { |heading| right.include?(heading) }
        unless left_headings.length <= 1 && right_headings.length <= 1 &&
            left_headings.length + right_headings.length == band_headings.length
          raise AdapterError, "Ambiguous stat heading ownership in stacked band"
        end

        column_regions(
          left, headings, band: index + 1, column: "left", heading: left_headings.first
        ) + column_regions(
          right, headings, band: index + 1, column: "right", heading: right_headings.first
        )
      end
    end

    # Orders the complete left independent column before the complete right.
    def side_by_side_regions(lines, headings, layout, page_width)
      left, right = vertical_columns(lines, page_width)
      column_regions(
        left, headings, band: 1, column: "left",
        heading: layout.fetch(:first)
      ) + column_regions(
        right, headings, band: 1, column: "right",
        heading: layout.fetch(:second)
      )
    end

    # Splits stacked bands at verified full-width whitespace gaps before each
    # lower heading group. Rejects any line that crosses a cut.
    def horizontal_bands(lines, groups)
      remaining = lines
      bands = groups.drop(1).map do |group|
        lower_y = group.map(&:y_min).min
        upper_candidates = remaining.select { |line| line.y_min < lower_y }
        upper_max = upper_candidates.map(&:y_max).max
        raise AdapterError, "Missing upper band geometry" unless upper_max

        gap = lower_y - upper_max
        raise AdapterError, "Insufficient stacked-band gap: #{gap.round(4)}" if gap < MINIMUM_BAND_GAP

        cut = (upper_max + lower_y) / 2.0
        upper, remaining = remaining.partition { |line| line.y_max <= cut }
        if remaining.any? { |line| line.y_min < cut }
          raise AdapterError, "A line crosses the stacked-band cut"
        end

        upper
      end
      bands << remaining
    end

    # For a newly supported wrapped-title stacked page, isolate a trailing
    # cross-column region only after all headings and a full-width gap. If no
    # such cut is proved, the normal independent-column check rejects the page.
    def split_trailing_cross_column_region(lines, headings, page_width)
      midpoint = page_width / 2.0
      crossing = lines.select { |line| line.x_min < midpoint && line.x_max > midpoint }
      return [lines, []] if crossing.empty?

      start_y = crossing.map(&:y_min).min
      preceding, trailing = lines.partition { |line| line.y_min < start_y }
      return [lines, []] unless headings.all? { |heading| preceding.include?(heading) }

      upper_max = preceding.map(&:y_max).max
      return [lines, []] unless upper_max && start_y - upper_max >= MINIMUM_BAND_GAP

      [preceding, trailing]
    end

    # Splits left/right columns only when no line crosses the page midpoint.
    def vertical_columns(lines, page_width)
      midpoint = page_width / 2.0
      if lines.any? { |line| line.x_min < midpoint && line.x_max > midpoint }
        raise AdapterError, "A line crosses the independent-column midpoint"
      end

      left = lines.select { |line| line.x_max <= midpoint }
      right = lines.select { |line| line.x_min >= midpoint }
      raise AdapterError, "Both independent columns must contain lines" if left.empty? || right.empty?

      gap = right.map(&:x_min).min - left.map(&:x_max).max
      if gap < MINIMUM_COLUMN_GAP
        raise AdapterError, "Insufficient independent-column gap: #{gap.round(4)}"
      end

      [left, right]
    end

    # Converts one column into stat and separately reviewed region segments.
    def column_regions(lines, headings, band:, column:, heading:)
      segments = semantic_segments(lines, headings)
      if heading && !segments.first.any? { |line| line.xml_index == heading.xml_index }
        raise AdapterError, "Stat heading is outside the first column region"
      end

      segments.each_with_index.map do |segment, index|
        caption = index.positive? && caption_candidate?(segment, headings)
        role = if index.zero?
          "stat-block"
        elsif caption
          "image-caption-candidate"
        else
          "unclassified-region"
        end
        review_reason = if index.zero?
          nil
        elsif caption
          "Caption-to-artwork association requires independent image geometry or operator review"
        else
          "Unclassified region at band #{band}, column #{column} requires review"
        end

        {
          lines: segment,
          role: role,
          band: band,
          column: column,
          review_reason: review_reason
        }
      end
    end

    # Merges ordinary internal whitespace; only structural boundaries split regions.
    def semantic_segments(lines, headings)
      candidates = segment_column(lines)
      typical_height = median_height(lines)
      candidates.drop(1).each_with_object([candidates.first]) do |segment, merged|
        if separate_region_boundary?(segment, headings, typical_height)
          merged << segment
        else
          merged[-1] = merged[-1] + segment
        end
      end
    end

    # Recognizes intermediate-height sidebars and repeated labels as boundaries.
    def separate_region_boundary?(segment, headings, typical_height)
      return true if caption_candidate?(segment, headings)

      height = segment.first.height
      height >= typical_height * 1.15 && height < typical_height * HEADING_HEIGHT_RATIO
    end

    # Returns the lower median line height for structural comparisons.
    def median_height(lines)
      heights = lines.map(&:height).sort
      raise AdapterError, "Cannot segment an empty column" if heights.empty?

      heights[(heights.length - 1) / 2]
    end

    # Splits sorted column lines at gaps of at least 20 points.
    def segment_column(lines)
      sorted = lines.sort_by { |line| [line.y_min, line.x_min, line.xml_index] }
      segments = []
      current = []
      current_max = nil
      sorted.each do |line|
        if !current.empty? && line.y_min - current_max >= MINIMUM_REGION_GAP
          segments << current
          current = []
          current_max = nil
        end
        current << line
        current_max = line.y_max if current_max.nil? || line.y_max > current_max
      end
      segments << current unless current.empty?
      segments
    end

    # Recognizes a repeated stat-heading label as a caption candidate only.
    def caption_candidate?(segment, headings)
      text = normalize_text(segment.map(&:text).join(" "))
      headings.any? { |heading| normalize_text(heading.text) == text }
    end

    # Normalizes text only for caption comparison, never for emitted Markdown.
    def normalize_text(text)
      text.to_s.unicode_normalize(:nfkc).downcase.gsub(/[[:space:]]+/, " ").strip
    end

    # Preserves footer words in a separate marginalia region.
    def margin_regions(lines)
      return [] if lines.empty?

      segment_column(lines).map do |segment|
        {
          lines: segment,
          role: "marginalia",
          band: 0,
          column: "margin",
          review_reason: nil
        }
      end
    end

    # Renders verified wrapped title fragments together before their CR/XP
    # metadata, while retaining both original input lines in region diagnostics.
    # Rejects fragments separated by unrelated content or assigned to different regions.
    def region_text(lines, wrapped_titles)
      fragments = wrapped_titles.values
      wrapped_titles.each do |first, second|
        next unless lines.include?(first) || lines.include?(second)

        first_index = lines.index(first)
        second_index = lines.index(second)
        unless first_index && second_index && first_index < second_index &&
            lines[(first_index + 1)...second_index].all? { |line| line.text.match?(CR_ROLE_PATTERN) }
          raise AdapterError, "Wrapped stat title is split by unrelated content or regions"
        end
      end

      lines.filter_map do |line|
        next if fragments.include?(line)

        second = wrapped_titles[line]
        second ? "#{line.text} #{second.text}" : line.text
      end
    end

    # Emits every region with stable geometry markers and every input word once.
    def render_regions(regions, layout, wrapped_titles)
      rendered = regions.each_with_index.map do |region, index|
        region[:id] = index + 1
        lines = region.fetch(:lines)
        attributes = [
          "id=#{region.fetch(:id)}",
          "role=#{region.fetch(:role)}",
          "layout=#{layout.fetch(:type)}",
          "band=#{region.fetch(:band)}",
          "column=#{region.fetch(:column)}",
          format("xMin=%.4f", lines.map(&:x_min).min),
          format("yMin=%.4f", lines.map(&:y_min).min),
          format("xMax=%.4f", lines.map(&:x_max).max),
          format("yMax=%.4f", lines.map(&:y_max).max)
        ]
        attributes << "review=required" if region[:review_reason]
        ([
          "<!-- NATIVE REGION #{attributes.join(' ')} -->",
          *region_text(lines, wrapped_titles),
          "<!-- /NATIVE REGION -->"
        ]).join("\n")
      end
      rendered.join("\n\n") + "\n"
    end

    # Summarizes one emitted region for receipt and operator diagnostics.
    def region_summary(region)
      lines = region.fetch(:lines)
      {
        "id" => region.fetch(:id),
        "role" => region.fetch(:role),
        "band" => region.fetch(:band),
        "column" => region.fetch(:column),
        "line_count" => lines.length,
        "word_count" => lines.sum { |line| line.words.length },
        "x_min" => lines.map(&:x_min).min,
        "y_min" => lines.map(&:y_min).min,
        "x_max" => lines.map(&:x_max).max,
        "y_max" => lines.map(&:y_max).max,
        "review_reason" => region[:review_reason]
      }
    end
  end
end
