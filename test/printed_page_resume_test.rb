# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require "yaml"

# Exercises both CLI entry points with deterministic PDF, OCR and extraction tools.
class PrintedPageResumeTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  # Failed extraction must preserve OCR across backends without caching ordinary extraction.
  def test_resume_after_failure_and_backend_switch
    with_book do
      convert("convert", "--backend", "docling", fail_page: "2", expected: 1)
      assert_equal %w[1 2], rendered
      assert_equal %w[1 2], extracted

      convert("convert")
      assert_equal %w[1 2], rendered
      assert_equal %w[1 2 1 2], extracted
      assert_includes markdown, "<!-- Printed Page 1 -->"
      assert_includes markdown, "<!-- Printed Page 2 -->"
      resumed = markdown

      convert("convert-cached")
      assert_equal %w[1 2], rendered
      assert_equal 6, extracted.size
      convert("convert-cached")
      assert_equal 6, extracted.size

      %w[convert convert-cached].each do |command|
        convert(command, "--no-page-cache")
        assert_equal resumed, markdown
      end
      assert_equal %w[1 1 1 2 2 2], rendered
      assert_equal 10, extracted.size
    end
  end

  # A changed PDF invalidates probes even when the input path stays the same.
  def test_source_and_offset
    with_book do
      convert("convert", "--printed-page-offset", "1")
      assert_empty rendered
      refute_path_exists File.join(@directory, "out", ".page-cache")
      convert("convert")
      convert("convert")
      assert_equal %w[1 2], rendered
      File.write(@input, "replacement PDF")
      convert("convert")
      assert_equal %w[1 1 2 2], rendered
    end
  end

  # Partially populated checkpoints resume per physical page. Corruption is a miss.
  def test_partial_and_corrupt_checkpoints
    with_book do
      convert("convert")
      original = markdown
      first, second = Dir.glob(File.join(@directory, "out", ".page-cache", "*", "visual-*.json")).sort
      File.delete(second)
      convert("convert")
      assert_equal %w[1 2 2], rendered
      assert_equal original, markdown
      File.write(first, "{")
      convert("convert")
      assert_equal %w[1 1 2 2], rendered
      assert_equal original, markdown
    end
  end

  # A source changed during extraction must not leave usable checkpoints or output.
  def test_rejects_source_change_during_conversion
    with_book do
      convert("convert", change_source: true, expected: 1)
      assert_empty Dir.glob(File.join(@directory, "out", ".page-cache", "*", "visual-*.json"))
      assert_empty Dir.glob(File.join(@directory, "out", "*.md"))
      File.write(@input, "test PDF")
      convert("convert")
      assert_equal %w[1 1 2 2], rendered
    end
  end

  private

  # Yields a temporary two-page fixture and tool directory. I/O and assertion errors propagate.
  def with_book
    Dir.mktmpdir do |directory|
      @directory = directory
      @input = File.join(directory, "book.pdf")
      File.write(@input, "test PDF")
      config = YAML.safe_load_file(File.join(ROOT, "config/conversion.yml"))
      config.fetch("processing")["parallel_workers"] = 1
      File.write(File.join(directory, "config.yml"), config.to_yaml)
      tool("pdfinfo", 'printf "Pages: 2\\nPage 1 size: 612 x 792 pts\\nPage 2 size: 612 x 792 pts\\n"')
      tool("qpdf", <<~'SH')
        case "$1" in
          --json) echo '{"pagelabels":[]}' ;;
          --check) exit 0 ;;
          *) echo "$4" > "$6" ;;
        esac
      SH
      tool("pdffonts", "exit 0")
      tool("pdftotext", 'test "$1" = -f || echo "$CONTENT"')
      tool("pdftoppm", <<~'SH')
        for prefix do true; done
        case "$prefix" in *-left-color) echo "$2" >> "$BOOK/rendered" ;; esac
        echo "$2" > "$prefix.png"
      SH
      tool("tesseract", <<~'SH')
        printf '5\t1\t1\t1\t1\t1\t100\t430\t45\t30\t90\t%s\n' "$(cat "$1")"
      SH
      tool("docling", <<~'SH')
        if [ "$CHANGE_SOURCE" = true ]; then echo changed > "$BOOK/book.pdf"; fi
        page=$(cat "$1")
        echo "$page" >> "$BOOK/extracted"
        if [ "$page" = "$FAIL_PAGE" ]; then echo "forced failure" >&2; exit 23; fi
        echo "$CONTENT" > "$5/page.md"
      SH
      yield
    end
  end

  # Writes one executable shell fixture. Filesystem errors propagate.
  def tool(name, script)
    path = File.join(@directory, name)
    File.write(path, "#!/bin/sh\n#{script}\n")
    File.chmod(0o755, path)
  end

  # Runs one CLI with optional failure injection and checks its exit status and diagnostics.
  def convert(command, *options, fail_page: "", change_source: false, expected: 0)
    env = {
      "PATH" => [@directory, ENV.fetch("PATH")].join(File::PATH_SEPARATOR),
      "CHANGE_SOURCE" => change_source.to_s,
      "BOOK" => @directory, "FAIL_PAGE" => fail_page, "CONTENT" => "native text " * 20
    }
    output, status = Open3.capture2e(
      env, RbConfig.ruby, File.join(ROOT, "bin", command), @input,
      "--config", File.join(@directory, "config.yml"), "--output-dir", File.join(@directory, "out"), *options
    )
    assert_equal expected, status.exitstatus, output
    diagnostic = change_source ? "Source PDF changed" : "forced failure"
    assert_includes output, expected.zero? ? "Conversion state: READY" : diagnostic
  end

  # Returns sorted page numbers sent for rendering, or none before the first probe.
  def rendered
    path = File.join(@directory, "rendered")
    File.exist?(path) ? File.readlines(path, chomp: true).sort : []
  end

  # Returns the extraction log in invocation order. Missing logs raise.
  def extracted
    File.readlines(File.join(@directory, "extracted"), chomp: true)
  end

  # Returns the assembled Markdown bytes. Missing output raises.
  def markdown
    File.binread(File.join(@directory, "out", "book_LLM_Edition.md"))
  end
end
