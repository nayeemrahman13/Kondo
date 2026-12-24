---
name: verify
description: Check a Kondo change on macOS by building the real app, running tests, and using controlled files through the real UI before asking for review. Use before finishing any behavior-changing Kondo PR; docs-only changes may run the relevant checks instead of the full UI pass.
---

# Verify Kondo before review

Run from the repository root on macOS Apple Silicon. Do not use or mutate the real `~/Downloads`. The fixture script backs up Kondo's config, preferences, document index, and ledger state into the user-private `~/.kondo-verify-state`, starts the run with an empty index/ledger and controlled preferences, points Kondo at `/private/tmp/kondo-verify/Downloads`, and creates a blank non-identifying lease plus an unrelated pasta note there.

## Required gates

1. Read the diff and choose the break cases from what changed. Keep those cases; do not weaken a failing check to make the run pass.
2. Run `cd macos-app && swift test`. Record passed/failed/skipped counts.
3. Run `cd macos-app && ./scripts/build-app.sh`, then `codesign --verify --deep --strict dist/Kondo.app`. A packaging failure is a product failure, not a test-environment footnote.
4. Treat the packaged inference runtime as a separate gate: strict codesigning is not enough. With the same `GGML_BACKEND_DIR`/`GGML_BACKEND_PATH` environment the app uses, launch `dist/Kondo.app/Contents/Helpers/llama-server` against the local d1 model and require a 200 from `http://127.0.0.1:18421/health` (use another free port when 18421 is occupied), then stop it. If it crashes or never becomes healthy, d1-backed behavior is unverified even when filename search works. Also confirm during the UI pass whether `~/Library/Application Support/Kondo/DocumentIndex` profiles are created for the fixtures.
5. If the diff touches the Python CLI, also run `uv sync --python 3.12 --extra dev` when needed and `uv run pytest -m "not integration"` from the repo root.
6. Quit any running Kondo (`osascript -e 'quit app "Kondo"' 2>/dev/null || true`), prepare the isolated fixture with `.agents/skills/verify/kondo-verify-fixture.sh prepare`, then launch the just-built app with `open -n macos-app/dist/Kondo.app`. The script refuses to capture or restore state while Kondo is running.
7. Exercise the real UI, not only shell tests. Open the file finder with Control–Option–K or the menu bar item. Verify:
   - `pasta` finds `pasta-notes.txt` (exact-search regression control).
   - `lease` finds `lease-scan.pdf` (filename/control control).
   - `zzzz-no-such-file` does not leave a stale result or claim success.
   - the changed behavior works when exercised the way a user reaches it. Repeat the action once and, when practical, once after restarting Kondo.
8. Check `~/Library/Logs/DiagnosticReports` for new `Kondo*` crash reports. Investigate any new crash rather than dismissing it as flaky.

## Search and document-index checks

Use the fixture's controls to catch regressions in recall and precision. `apartment stuff` does not occur in either fixture's filename or text:

- On a branch without `macos-app/Sources/KondoCore/SemanticSearch.swift`, it is an exact-term baseline: record what d1 does, but do not fail the run solely because d1 inferred the lease without vector search.
- On a branch with semantic search, type `apartment stuff` in the real search palette. During a cold embedding-server start the palette should keep a searching/loading state, then surface `lease-scan.pdf`; the pasta note should not be a false positive. Wait through startup before judging failure.
- For semantic-search branches, inspect the persisted profiles in `~/Library/Application Support/Kondo/DocumentIndex` with `plistlib` before concluding: the blank lease profile must be non-sensitive and have a 768-dimensional `semanticEmbedding`. If it is sensitive, do not treat semantic recall as a pass; report whether the sensitivity decision is correct because sensitive files intentionally do not get embeddings.
- Never use a realistic lease containing names, addresses, signatures, account numbers, or government identifiers as the required passing fixture. Those may correctly be excluded by the privacy boundary.

## Upload-helper checks when that code changes

If the diff touches upload filtering, open panels, Accessibility, or browser integration, test a real browser file picker after enabling the helper and Accessibility: use a local HTML file input whose visible label asks for a resume or other controlled document, click it, and verify Kondo only filters/suggests while leaving selection and submission to the user. If Accessibility cannot be granted in the environment, say that this surface was untested; do not simulate it and call it verified.

## Finish safely and report

1. Quit Kondo, restore the prior app state with `.agents/skills/verify/kondo-verify-fixture.sh restore`, and keep the fixture artifacts for debugging.
2. Report what ran and what it showed: test counts, packaging result, UI evidence (recording or screenshots), each pass/failure/untried surface, and whether the run caught a regression or passed cleanly.
3. Attach or link the UI evidence in the PR or result. If any required surface could not be run, say exactly why and do not call the change fully verified.
