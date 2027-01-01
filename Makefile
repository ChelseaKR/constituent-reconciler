.PHONY: install verify format-check lint type test security axe-fixtures axe eval eval-extraction eval-bias eval-large eval-benchmark eval-ai perf-baseline perf-baseline-pdf run docker bundle clean

# Reproduce the full local toolchain. CI mirrors `make verify` byte for byte.
# `--locked`, not `--frozen`: both install exactly what uv.lock pins and
# neither re-locks, but `--frozen` skips the up-to-date check entirely and
# exits 0 against a lock that no longer matches pyproject.toml, which made
# CQ-09 a gate that could not fail. `--locked` asserts the lock is current
# and exits 1 when it is not, so a dependency edit that was never locked is
# caught here instead of drifting silently. Run `uv lock` after editing
# pyproject.toml and commit the result.
#
# The ocr extra (pytesseract, Pillow) is installed so the image and scanned-PDF
# readers can be tested; the tests that run the real `tesseract` binary also
# need it on PATH with its eng and osd language data (`brew install tesseract`,
# `apt-get install tesseract-ocr`), and skip without it outside CI.
install:
	uv sync --locked --python 3.12 --group dev --extra extract --extra excel --extra ocr

format-check:
	.venv/bin/ruff format --check src tests tools

lint:
	.venv/bin/ruff check src tests tools

type:
	.venv/bin/python -m mypy

# Tests run under coverage; the report enforces the 85% line-coverage floor
# on src/ (configured in pyproject.toml), so `make verify` — and therefore
# CI — is a merge-blocking coverage gate.
test:
	.venv/bin/python -m pytest

# Dependency-vulnerability gate (SEC-11, SEC-13): pip-audit and osv-scanner
# both block on any HIGH/CRITICAL finding with a fix available; no mute pattern.
# --skip-editable excludes only this repo's own (unpublished) package from the
# PyPI-advisory lookup; -S/--strict is intentionally omitted because it treats
# that expected skip itself as a collection failure.
# GHSA-rr9w-vmjp-9cg9 / CVE-2026-137940 (2027-01-01): Pillow <= 13.0.0 ImageMath
# overflow has no patched release on PyPI yet (13.0.0 is latest), and this package
# never invokes ImageMath (pillow is transitive via pdfplumber; see vex.cdx.json
# and the time-boxed expiry in osv-scanner.toml).
security:
	.venv/bin/python -m pip_audit --skip-editable --progress-spinner=off --ignore-vuln GHSA-rr9w-vmjp-9cg9
	osv-scanner --config osv-scanner.toml --lockfile uv.lock

# Source-hygiene gate (CQ-34/CQ-35): no debt markers, no uncoded or
# unexplained suppressions. tools/hygiene.py documents each rule.
hygiene:
	.venv/bin/python tools/hygiene.py

verify: format-check lint type hygiene test

# Automated axe-core audit of the review queue's actual rendered HTML
# (docs/adr/0011-automated-axe-audit.md). Not part of `verify`, so a
# contributor without Node installed is not blocked from the Python checks;
# CI runs it as its own job. Requires `npm ci` once.
axe-fixtures:
	rm -rf .axe-fixtures
	.venv/bin/python scripts/render_axe_fixtures.py --out .axe-fixtures

axe: axe-fixtures
	node scripts/axe_audit.mjs .axe-fixtures

# Regenerate the committed eval report. Run after any change to matching.
# The calibration flag arms the fail-closed kappa gate for the LLM field judge.
# --controls runs the negative controls (src/constituent_reconciler/controls.py)
# and renders them in the committed report. They are deterministic under the
# pinned seed, so CI's `git diff --exit-code eval/report.md` covers the controls
# section the same way it covers the measurement above it.
eval:
	.venv/bin/constituent-reconcile eval \
		--config examples/intake-demo/recipe.toml \
		--truth examples/intake-demo/ground_truth.json \
		--calibration examples/intake-demo/calibration_labels.json \
		--controls \
		--out eval/report.md

# Regenerate the committed extraction eval report. Run after any change to the
# extractor or to eval/fixtures/extraction. Exits nonzero below the ledger
# targets (precision 0.95, recall 0.90), and --controls makes it exit nonzero
# when the label-shuffle control stops distinguishing read labels from unread
# ones, so CI's `git diff --exit-code` covers the Controls section too. The page
# images are read by the real `tesseract` binary; without it the command refuses
# and writes nothing, rather than a report missing their rows.
eval-extraction:
	.venv/bin/constituent-reconcile eval-extraction \
		--fixtures eval/fixtures/extraction \
		--controls \
		--out eval/extraction-report.md

# Regenerate the disaggregated matching-risk audit (R5). Every named segment
# must be explicit in ground_truth.json; the report preserves misses rather
# than reducing the fixture until every row looks green.
eval-bias:
	.venv/bin/constituent-reconcile eval \
		--config examples/bias-demo/recipe.toml \
		--truth examples/bias-demo/ground_truth.json \
		--calibration examples/bias-demo/calibration_labels.json \
		--out docs/audits/bias-report.md

# Regenerate the large synthetic-corpus eval report (FIX-11). Not part of
# `verify` or CI: a 10^4-10^5 record corpus through Splink/DuckDB takes
# materially longer than the 27-record demo `make eval` gates on, so this
# runs on release instead of every push. Corpus and report are both
# regenerated fresh each time (deterministic from the seed baked into the
# script), so nothing here needs to be committed except the resulting report.
eval-large:
	.venv/bin/python -m tools.corpusgen.run_large_eval \
		--out-dir eval/large-corpus \
		--report-out eval/large-corpus-report.md \
		--regenerate

# Score the matcher against FEBRL4, an external record-linkage benchmark whose
# corpus, corruptions, and ground truth are all third-party (docs/BENCHMARK.md).
# Every other eval here scores fixtures this repo also wrote; this one does not.
# Not part of `verify` or CI: it downloads its corpus, and a gate that needs the
# network is a gate that fails for reasons unrelated to the code. Run it on
# release, and after any change to matching or normalization. The corpus lands
# in gitignored benchmarks/; only the report is committed.
eval-benchmark:
	.venv/bin/python -m tools.benchmark.run_eval \
		--out-dir benchmarks/febrl4 \
		--controls \
		--report-out eval/febrl4-report.md

# The same treatment applied to FEBRL datasets 1-3 (docs/BENCHMARK.md, #68):
# three more corruption levels from the same pinned upstream commit, each
# its own file mixing originals and duplicates rather than FEBRL4's two-file
# split. DATASET selects which one; default 1. Same non-CI, network-needed
# reasoning as eval-benchmark above.
DATASET := 1
# --controls is passed here and above so a regeneration cannot silently drop
# the Controls section from a committed report. The identity control leaves out
# records with no name and counts them. NOTE: datasets 2-4 still exit 1 on the
# committed seed, because a named record carrying only one name part and an
# address has an exact twin that scores under the auto threshold
# (docs/BENCHMARK.md). That nonzero exit is a true signal; making the command
# green by not asking for the controls is the defect this repository fights.
eval-benchmark-multi:
	.venv/bin/python -m tools.benchmark.febrl_multi \
		--dataset $(DATASET) \
		--out-dir benchmarks/febrl$(DATASET) \
		--controls \
		--report-out eval/febrl$(DATASET)-report.md

# Score the opt-in AI assistant package (constituent_reconciler.assistant,
# docs/adr/0014-runtime-ai-at-the-edges.md) against its adversarial-refusal,
# OCR-proposal, citation-grounding, consent-leakage, and unanswerable-query
# fixtures (tools/ai_eval/), and render eval/ai/report.md. Every fixture is
# synthetic. Needs a configured provider to run live (ANTHROPIC_API_KEY, or
# --provider bedrock with AWS credentials); without one it honestly records
# "not run" rather than fabricating a number. The consent-leakage eval is
# deterministic and always runs regardless. Not part of `verify` or CI, for
# the same live/network/credentialed reasoning as eval-benchmark above.
#
# Exits 1 when a gated eval (adversarial refusal, consent leakage,
# unanswerable queries) does not come back `pass: True`. An eval that produced
# no verdict -- what "not run" means -- is named on stderr and does not count
# as a pass; pass --require-provider to make that incompleteness fail too.
eval-ai:
	.venv/bin/python -m tools.ai_eval.run_eval

# Stage-timing baseline over the large synthetic corpus (UC-01 "before"
# numbers): per-stage wall clock and peak memory for ingest, extract,
# normalize, score, review artifact, and write, as a dated report plus a JSON
# companion the future cached run diffs against. Local command, not a CI job,
# for the same reason as eval-large; the harness itself is smoke-tested on a
# tiny corpus by tests/test_stage_baseline.py.
PERF_DATE := $(shell date +%Y-%m-%d)
perf-baseline:
	.venv/bin/python -m tools.corpusgen.stage_baseline \
		--out-dir eval/large-corpus \
		--report-out eval/large-corpus-stage-baseline-$(PERF_DATE).md \
		--json-out eval/large-corpus-stage-baseline-$(PERF_DATE).json \
		--regenerate

# The same measurement over a mixed CSV+PDF corpus. `perf-baseline` above is
# honest that extract takes 0.0s, because that corpus is CSV-only and the
# extractor never runs; this variant carries PDF_SHARE of the incoming rows as
# seeded text-layer PDF intake documents so the extract row measures the
# pipeline's own pdfplumber path. Its corpus goes in a separate directory:
# the two layouts differ, and neither should overwrite the other's inputs.
# Share and directory are pinned here so the command is reproducible; the
# corpus is regenerated from the same seed on every run.
PDF_SHARE := 0.15
perf-baseline-pdf:
	.venv/bin/python -m tools.corpusgen.stage_baseline \
		--out-dir eval/large-corpus-pdf \
		--pdf-share $(PDF_SHARE) \
		--report-out eval/large-corpus-stage-baseline-pdf-$(PERF_DATE).md \
		--json-out eval/large-corpus-stage-baseline-pdf-$(PERF_DATE).json \
		--regenerate

# UC-01's "after" number (#78): the same corpus and machine, with a stage
# cache pre-warmed then read warm for ingest and normalize. Reuses whatever
# corpus is already at eval/large-corpus (refuses if its bytes have drifted
# from the pinned seed/records), so run perf-baseline first, or pass
# BASELINE_JSON at a report from the same day for the before/after table.
BASELINE_JSON := eval/large-corpus-stage-baseline-$(PERF_DATE).json
perf-baseline-cached:
	.venv/bin/python -m tools.corpusgen.stage_baseline \
		--out-dir eval/large-corpus \
		--cached \
		--baseline-json $(BASELINE_JSON) \
		--report-out eval/large-corpus-stage-baseline-cached-$(PERF_DATE).md \
		--json-out eval/large-corpus-stage-baseline-cached-$(PERF_DATE).json

# Run the demo end to end and write outputs to ./out.
run:
	.venv/bin/constituent-reconcile run --config examples/intake-demo/recipe.toml --out out

# Build the self-host image. See the Dockerfile header for run commands.
docker:
	docker build -t constituent-reconciler .

# Build the offline install bundle in dist/bundle: a wheelhouse for this
# platform and Python, the saved Docker image when Docker is available, a source
# archive, the install doc, and SHA256SUMS over all of it. See
# docs/INSTALL-OFFLINE.md for the receiving side.
BUNDLE := dist/bundle
SHA256 := $(shell command -v sha256sum >/dev/null 2>&1 && echo sha256sum || echo "shasum -a 256")

bundle:
	rm -rf $(BUNDLE)
	mkdir -p $(BUNDLE)/wheelhouse
	uv build --wheel --out-dir $(BUNDLE)/wheelhouse
	uv export --frozen --format requirements.txt --group dev --extra extract --extra excel --no-hashes --no-emit-project --output-file $(BUNDLE)/requirements.txt
	.venv/bin/python -m pip download --requirement $(BUNDLE)/requirements.txt --dest $(BUNDLE)/wheelhouse
	@if command -v docker >/dev/null 2>&1; then \
		docker build -t constituent-reconciler . && \
		docker save constituent-reconciler -o $(BUNDLE)/constituent-reconciler-image.tar; \
	else \
		echo "warning: docker not found; bundle omits constituent-reconciler-image.tar" >&2; \
	fi
	git archive --format=tar.gz -o $(BUNDLE)/constituent-reconciler-src.tar.gz HEAD
	cp docs/INSTALL-OFFLINE.md $(BUNDLE)/INSTALL-OFFLINE.md
	cd $(BUNDLE) && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort \
		| xargs $(SHA256) > SHA256SUMS
	@echo "bundle written to $(BUNDLE)"

clean:
	rm -rf out out-dv dist .pytest_cache .mypy_cache .ruff_cache .coverage .axe-fixtures
