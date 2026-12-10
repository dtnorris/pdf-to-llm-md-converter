# frozen_string_literal: true

require "fileutils"
require "minitest/autorun"
require "minitest/mock"
require "tmpdir"
require "yaml"

require_relative "../lib/converter"

class ConverterProgressEventsTest < Minitest::Test

  class ConcurrentFakeAdapter
    attr_reader :maximum_concurrent

    def initialize
      @active = 0
      @maximum_concurrent = 0
      @mutex = Mutex.new
    end

    def convert(input:, output_dir:)
      FileUtils.mkdir_p(output_dir)

      @mutex.synchronize do
        @active += 1
        @maximum_concurrent = [@maximum_concurrent, @active].max
      end

      sleep 0.05

      "# Converted #{File.basename(input)}"
    ensure
      @mutex.synchronize { @active -= 1 }
    end
  end

  class FakeAdapter
    def convert(input:, output_dir:)
      FileUtils.mkdir_p(output_dir)
      "# Converted #{File.basename(input)}"
    end
  end

  class RecordingReporter
    attr_reader :events

    def initialize
      @events = []
    end

    def inspect_pdf(total_pages:)
      @events << [:inspect_pdf, total_pages]
    end

    def start_preprocessing(total_pages:)
      @events << [:start_preprocessing, total_pages]
    end

    def preprocessing_advance(current:, total_pages:)
      @events << [:preprocessing_advance, current, total_pages]
    end

    def start_conversion(total_pages:)
      @events << [:start_conversion, total_pages]
    end

    def advance(current:, total_pages:)
      @events << [:advance, current, total_pages]
    end

    def validation(result:)
      @events << [:validation, result.valid]
    end
  end

  class TestConverter < PdfToLlmMd::Converter
    private

    def pdf_page_count(_input)
      3
    end

    def pdf_page_labels(_input, _pages)
      {}
    end

    def extract_page(input:, page:, tmpdir:)
      output_path = File.join(tmpdir, "page-#{page}.pdf")
      File.write(output_path, "fake PDF page #{page}")
      output_path
    end
  end

  class EightPageTestConverter < TestConverter
    private

    def pdf_page_count(_input)
      8
    end
  end

  def test_converts_up_to_four_pages_concurrently
    Dir.mktmpdir do |tmpdir|
      input_path = File.join(tmpdir, "sample.pdf")
      output_dir = File.join(tmpdir, "build")
      config_path = File.join(tmpdir, "conversion.yml")

      File.write(input_path, "%PDF fake fixture")

      File.write(
        config_path,
        {
          "output" => {
            "filename_suffix" => "_LLM_Edition.md"
          },
          "validation" => {
            "require_page_markers" => true,
            "minimum_characters_per_page" => 0,
            "maximum_blank_page_ratio" => 1.0,
            "flag_patterns" => []
          }
        }.to_yaml
      )

      adapter = ConcurrentFakeAdapter.new

      converter = EightPageTestConverter.new(
        config_path: config_path,
        adapter: adapter
      )

      converter.convert(
        input: input_path,
        output_dir: output_dir
      )

      assert_equal 4, adapter.maximum_concurrent
    end
  end

  def test_honors_parallel_worker_configuration
    Dir.mktmpdir do |tmpdir|
      input_path = File.join(tmpdir, "sample.pdf")
      output_dir = File.join(tmpdir, "build")
      config_path = File.join(tmpdir, "conversion.yml")

      File.write(input_path, "%PDF fake fixture")

      File.write(
        config_path,
        {
          "processing" => {
            "parallel_workers" => 3
          },
          "output" => {
            "filename_suffix" => "_LLM_Edition.md"
          },
          "validation" => {
            "require_page_markers" => true,
            "minimum_characters_per_page" => 0,
            "maximum_blank_page_ratio" => 1.0,
            "flag_patterns" => []
          }
        }.to_yaml
      )

      adapter = ConcurrentFakeAdapter.new

      converter = EightPageTestConverter.new(
        config_path: config_path,
        adapter: adapter
      )

      converter.convert(
        input: input_path,
        output_dir: output_dir
      )

      assert_equal 3, adapter.maximum_concurrent
    end
  end

  def test_emits_structured_progress_events
    Dir.mktmpdir do |tmpdir|
      input_path = File.join(tmpdir, "sample.pdf")
      output_dir = File.join(tmpdir, "build")
      config_path = File.join(tmpdir, "conversion.yml")

      File.write(input_path, "%PDF fake fixture")

      File.write(
        config_path,
        {
          "output" => {
            "filename_suffix" => "_LLM_Edition.md"
          },
          "validation" => {
            "require_page_markers" => true,
            "minimum_characters_per_page" => 0,
            "maximum_blank_page_ratio" => 1.0,
            "flag_patterns" => []
          }
        }.to_yaml
      )

      reporter = RecordingReporter.new

      converter = TestConverter.new(
        config_path: config_path,
        adapter: FakeAdapter.new
      )

      result = converter.convert(
        input: input_path,
        output_dir: output_dir,
        progress: reporter
      )

      assert result.validation.valid

      assert_equal(
        [
          [:inspect_pdf, 3],
          [:start_conversion, 3],
          [:advance, 1, 3],
          [:advance, 2, 3],
          [:advance, 3, 3],
          [:validation, true]
        ],
        reporter.events
      )
    end
  end


  def test_emits_preprocessing_progress_events_from_visual_detection
    Dir.mktmpdir do |tmpdir|
      input_path = File.join(tmpdir, "sample.pdf")
      output_dir = File.join(tmpdir, "build")
      config_path = File.join(tmpdir, "conversion.yml")

      File.write(input_path, "%PDF fake fixture")
      File.write(
        config_path,
        {
          "output" => {
            "filename_suffix" => "_LLM_Edition.md"
          },
          "validation" => {
            "require_page_markers" => true,
            "minimum_characters_per_page" => 0,
            "maximum_blank_page_ratio" => 1.0,
            "flag_patterns" => []
          }
        }.to_yaml
      )

      reporter = RecordingReporter.new
      converter = TestConverter.new(
        config_path: config_path,
        adapter: FakeAdapter.new
      )

      visible_extract = ->(input:, pages:, total_pages:) { {} }
      visual_extract = lambda do |input:, pages:, total_pages:, known_labels:, progress:, cache:|
        assert_nil cache
        progress.call(current: 0, total_pages: pages.length)
        pages.each_index do |index|
          progress.call(current: index + 1, total_pages: pages.length)
        end
        {}
      end

      PdfToLlmMd::VisiblePageNumbers.stub(:extract, visible_extract) do
        PdfToLlmMd::VisualPageNumbers.stub(:extract, visual_extract) do
          converter.convert(
            input: input_path,
            output_dir: output_dir,
            progress: reporter
          )
        end
      end

      assert_equal [
        [:start_preprocessing, 3],
        [:preprocessing_advance, 1, 3],
        [:preprocessing_advance, 2, 3],
        [:preprocessing_advance, 3, 3]
      ], reporter.events.select { |event| event.first.to_s.include?("preprocessing") }

      preprocessing_done = reporter.events.index([:preprocessing_advance, 3, 3])
      conversion_started = reporter.events.index([:start_conversion, 3])
      assert_operator preprocessing_done, :<, conversion_started
    end
  end

  def test_reports_selected_range_total_in_progress_bar
    Dir.mktmpdir do |tmpdir|
      input_path = File.join(tmpdir, "sample.pdf")
      output_dir = File.join(tmpdir, "build")
      config_path = File.join(tmpdir, "conversion.yml")

      File.write(input_path, "%PDF fake fixture")

      File.write(
        config_path,
        {
          "output" => {
            "filename_suffix" => "_LLM_Edition.md"
          },
          "validation" => {
            "require_page_markers" => true,
            "minimum_characters_per_page" => 0,
            "maximum_blank_page_ratio" => 1.0,
            "flag_patterns" => []
          }
        }.to_yaml
      )

      reporter = RecordingReporter.new

      converter = TestConverter.new(
        config_path: config_path,
        adapter: FakeAdapter.new
      )

      converter.convert(
        input: input_path,
        output_dir: output_dir,
        from_page: 2,
        to_page: 3,
        progress: reporter
      )

      assert_includes reporter.events, [:inspect_pdf, 3]
      assert_includes reporter.events, [:start_conversion, 2]
      assert_includes reporter.events, [:advance, 1, 2]
      assert_includes reporter.events, [:advance, 2, 2]
    end
  end
end
