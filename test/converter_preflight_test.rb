# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require "yaml"

# Exercises dependency admission through the public converter CLI.
class ConverterPreflightTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  # Both Docling-capable modes refuse a missing configured executable before invoking pdfinfo.
  def test_missing_docling_exits_before_pdf_inspection
    Dir.mktmpdir do |directory|
      config = YAML.safe_load_file(File.join(ROOT, "config/conversion.yml"))
      config.fetch("converter")["executable"] = File.join(directory, "missing docling")
      config_path = File.join(directory, "conversion.yml")
      File.write(config_path, config.to_yaml)
      input = File.join(ROOT, "fixtures/labyrinth_sample_2_pages.pdf")
      output = File.join(directory, "output")
      %w[pdfinfo qpdf pdftotext].each do |tool|
        path = File.join(directory, tool)
        File.write(path, "#!/bin/sh\necho 'unexpected #{tool} invocation' >&2\nexit 99\n")
        File.chmod(0o755, path)
      end

      %w[auto docling].each do |backend|
        stdout, stderr, status = Open3.capture3(
          { "PATH" => "#{directory}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH')}" },
          RbConfig.ruby, File.join(ROOT, "bin/convert"), input,
          "--config", config_path, "--output-dir", output, "--backend", backend
        )

        assert_equal 1, status.exitstatus
        assert_empty stdout
        assert_match(/Configured Docling executable .* is unavailable/, stderr)
        assert_includes stderr, "source .venv/bin/activate"
        refute_includes stderr, "unexpected pdfinfo invocation"
        refute_path_exists output
      end
    end
  end
end
