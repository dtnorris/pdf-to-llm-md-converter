# Persistent page cache

| Command | Reuse printed-page OCR | Reuse extracted text |
| --- | --- | --- |
| `bin/convert` | Yes | No |
| `bin/convert-cached` | Yes | Yes |
| Either with `--no-page-cache` | No | No |

Both commands check the required PDF tools and the configured Docling
executable used by `auto` or `docling` before preprocessing. If you installed Docling with `bin/setup`, run
`source .venv/bin/activate` from the converter checkout before converting.

Use the cache-enabled wrapper for a long conversion or when repeated extraction
would waste time:

```bash
bin/convert-cached input.pdf \
  --title "Document Title" \
  --output-dir build/document
```

The wrapper delegates to the existing `bin/convert` command after preloading the
cache extension, so the existing conversion, validation, receipt, and exit-status
behavior remains authoritative.

Repeat the command after a failure or interruption. Each completed visual
probe is saved atomically, including a successful probe with no candidates.
The preprocessing progress bar counts only the remaining OCR work and disappears
on a full hit. Failed probes are retried. The converter still checks embedded
and visible text labels and reevaluates neighboring numbers for the requested
range. `--printed-page-offset` skips printed-page
detection when a verified fixed mapping is available.

## Cache location

By default cached extraction and visual OCR results live beneath:

```text
<OUTPUT_DIR>/.page-cache/
```

`build/` is already ignored by this repository. Cache data is runtime/build
state and should not be committed or copied into the canonical Markdown corpus.

The wrapper can select a different location for both caches with:

```bash
bin/convert-cached input.pdf \
  --output-dir build/document \
  --page-cache-dir /path/to/cache
```

## Reuse and invalidation contract

Printed-page OCR uses a separate namespace keyed by the full PDF SHA-256,
the SHA-256 of `lib/visual_page_numbers.rb` (including the OCR settings) and
a fixed detector identity. Both commands can reuse those probes in the same
cache directory across backend and extraction configuration changes.
Previously saved backend-specific OCR probes need one fresh pass. Existing
extracted text entries remain usable.

An extraction cache namespace is derived from:

- SHA-256 of the complete source PDF;
- SHA-256 of the exact conversion configuration bytes; and
- requested adapter identity (`auto`, `docling`, `apple-vision`, or the adapter
  class identity for a programmatic caller).

The direct source-page native-bbox path uses the versioned extraction cache
identity `native-bbox:source-page-v1`. Earlier native-bbox checkpoints are not
reused in that namespace; they remain intact. Backend labels in conversion
receipts, other extraction namespaces and printed-page OCR reuse are unchanged.

Each checkpoint carries its identity and a SHA-256 of its Markdown or visual
OCR candidates. Invalid or corrupt entries become cache misses.

Changing the PDF, configuration or requested backend invalidates extraction
reuse. Only a PDF or detector change invalidates printed-page OCR reuse.

Title, page-range selection, and printed-page offset do not affect page
extraction itself and are intentionally not cache keys.

## Targeted repair

After fixing or investigating extraction behavior for one page, refresh only
that page:

```bash
bin/convert-cached input.pdf \
  --title "Document Title" \
  --output-dir build/document \
  --refresh-page 57
```

`--refresh-page` is repeatable.

The previous entry for a refreshed page is deleted before re-extraction. If the
new extraction fails, a later run cannot silently fall back to the old result.

Unchanged pages continue to come from the validated cache namespace. A targeted
extraction refresh reuses visual OCR checkpoints. Use `--no-page-cache` or a
fresh cache directory when reevaluating printed-page detection.

## Bypass

For a deliberately clean comparison run:

```bash
bin/convert-cached input.pdf --no-page-cache
```

This skips all checkpoint reads and writes and leaves any existing entries
intact. `--refresh-page` cannot be combined with `--no-page-cache`.

## Reproducibility boundary

The extraction cache fingerprints source bytes, configuration bytes, and adapter selection.
It does not fingerprint the converter source tree or installed external
model/tool binaries. This permits a targeted code repair to refresh one affected
page while retaining the previously accepted extraction of unaffected pages.
Use a fresh cache after upgrading the printed-page OCR tools when you want to
recompute their results.

When validating a broad extraction implementation change or upgraded external
dependency, use `--no-page-cache` or explicitly refresh every affected page.

The converter rechecks the source hash after visual detection and before
assembly when using OCR checkpoints. Cached extraction also verifies its
source. A detected change or disappearance discards the affected namespace
and fails the conversion.
