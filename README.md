<p align="left">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/kondo-logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/kondo-logo-light.svg">
    <img alt="Kondo" src="assets/kondo-logo-light.svg" width="240">
  </picture>
</p>

**Kondo** is an open-source, 100% on-device macOS Downloads tagger and smart browser upload picker powered by Liquid AI's **`d1-2B`** decision model.

No cloud APIs, no file uploads, and zero generative-LLM JSON parsing — Kondo runs single-pass, calibrated decision schemas locally on your Mac.

## Core Features

1. **Automatic Colored Finder Tagging**: Watches `~/Downloads` in the background, keeps your folder flat by default, applies multi-label macOS Finder Tags (including a red `Sensitive` tag for tax, banking, and credential files), preserves your original filenames unless you opt in to renaming generic files (like `IMG_4821.jpg`), and logs every action to a local SQLite ledger with 1-click Undo.
2. **Contextual file retrieval**. Kondo keeps an in-memory list of filenames, Finder tags, Spotlight keywords, and modification dates in the watched folder and one level of subfolders. File events refresh the list. With the upload helper and Accessibility enabled, Kondo filters only when the clicked control names a recognized file type or requirement. Generic controls like “Attach” leave the list unchanged. Chat requests and previously selected files can produce optional suggestions. Kondo stores the site hostname, file path and selection time locally for repeat suggestions. Use Clear to remove a filter. You choose the file and submit it yourself.
3. **Menu bar controls**: Find a file, check setup progress, or open Settings from the menu bar. The icon is on by default for new installations. Hide it in **Settings → General** and reopen Kondo from Applications to change settings later. Accessibility is optional and only needed for automatic upload filtering.

## Why does Kondo need a local model?

Kondo reads your files to tag them. Text from PDFs and documents, OCR from screenshots and scans, image thumbnails, the site a file came from, and file metadata. For tax forms, bank statements, API keys, and screenshots of private conversations, we believe that should never leave your Mac. The decision model (LiquidAI d1-2B, about 1.1 GB up front) and the EmbeddingGemma search model (278 MB) run entirely on your machine. No account, no API key, no per-file bill, and it works offline.

Rules and Spotlight do part of this job. Installers and obvious filenames don't need a model, and Kondo tries those first. The model earns its disk space on judgment calls. Telling an unpaid bill from a paid receipt, naming a screenshot from what's actually in it, ranking which file an "Upload Resume" dialog wants, and flagging sensitive files by their contents rather than their filenames. With a confidence score, so it says "not sure, review this" instead of guessing.

A cloud version would meter every download, send your W-2 to someone else's servers, and break the day a provider retires a model. We'd rather ship about 1.6 GB.

---

## Repository Structure

This monorepo contains the **native SwiftUI macOS app** (the product) and the **Python developer CLI** (the development and test harness):

- `macos-app/` — **Kondo.app** (Swift 6.2 / SwiftUI, `KondoCore`, `FSEvents` watcher, in-process Accessibility upload detector, and on-device `LiquidAI/d1-2B-GGUF` via `llama-server`). This is the supported end-user product.
- `src/downloads_manager/` & `macos/` — **Developer CLI** (`kondo` / `dm` alias, Python 3.12 via `uv`, `LiquidAI/d1-2B-MLX-4bit` via `mlx-vlm`, `launchd` `WatchPaths` background agent, and `UploadPickerHelper.app`). Same decision logic, used for scripting, development, and the fast test suite. End users should install Kondo.app instead.

---

## 1. Native macOS App (`macos-app/`)

Requires macOS 15+ (Apple Silicon) and Xcode / Swift 6.2+. Packaging the app requires `llama-server` on the build machine. The packaged app includes it.

```bash
cd macos-app

# Run Swift Testing unit suite
swift test

# Install the required packaging dependency
brew install llama.cpp

# Build, sign (Developer ID if present in Keychain, else ad-hoc), and package Kondo.app + Kondo.dmg
./scripts/build-app.sh --dmg
```

### Screenshot names on macOS

In **Settings → Categories**, turn on **Screenshots**. In Finder Tags mode, also enable **Allow renaming in Finder Tags mode**. This applies to generic filenames in the watched folder. Desktop captures are indexed for search but are not renamed.

Kondo uses Apple Vision Accurate for captures recognized by macOS metadata or a standard screenshot filename. The local d1 model chooses a naming strategy and selects visible text, such as the author and topic of a post or the site and page heading. For photos and memes it can choose from a small set of visual labels. If the model flags sensitive content, cannot identify a clear subject, or cannot finish naming, Kondo keeps the original name. Normal tagging and folder rules still apply.

### Working set and cleanup

In **Settings → Working Set**, Kondo can also watch your Desktop (the default macOS screenshot location), `~/Downloads` for AirDrop arrivals, and any working folders you add. All of these folders share one local index for search and upload matching. Kondo indexes files at each folder's top level and one level below. It does not tag, rename, or move files outside your primary watched folder.

In **Settings → Cleanup**, turn on **Suggest archive batches daily** to have the local d1 model review up to 20 files at a time. It looks for old one-time installers or exports, exact duplicates and content-level newer revisions across your working set, passes or coupons that expired at least 8 days ago according to an explicit date, and ephemeral screenshots older than 48 hours. A file is suggested only when the model is confident and also rates the file's usefulness as low. Nothing moves until you select suggestions and confirm. Approved files move into a `.Kondo Archive/<batch>` folder beside the original. Nothing is deleted. Each move is recorded in the ledger, and **Activity** offers **Undo** for one file or **Undo Batch** for the whole batch. Undo refuses to overwrite a file that now sits at the original path, or to restore an archived file that was edited after archiving.

The same pane lists **Exact Duplicates** separately: groups of byte-identical files found by checksum, with Kondo's suggested keeper first. This part is pure math, no model, so it appears before setup finishes and a duplicate is only ever claimed when the bytes match exactly. Archiving a copy goes through the same review-and-undo flow.

### Action & obligation triage

When Kondo classifies or indexes files, the local d1 model also flags **Needs Action** (unpaid bills, unsigned contracts, open deadlines), **Ready to Expense** (reimbursable receipts), and **Tax Relevant** (W-2, 1099, 1040, deductible receipts) documents. Review active items in **Settings → Actions** (with **Mark Done** per file revision), search for them in the file finder, or optionally apply matching Finder tags in Downloads via **Settings → Downloads → Tag action & obligation files**. When files need action, the menu bar icon shows it and the menu links straight to the Actions pane.

### Find a file from anywhere

After setup, press **Control–Option–K** (`⌃⌥K`) or choose **Find a File…** in the Kondo menu. General settings lets you toggle the shortcut or pick another preset (`⌃⌥K`, `⌃⌥F`, `⌥⇧Space`, `⌃⇧Space`).

Start typing a filename, tag, folder, action (`needs action`, `ready to expense`, `tax`), or a phrase like “Stripe invoices last month”. The palette searches the watched folder and its immediate subfolders, including locally indexed Spotlight text where available, and uses a single-pass on-device d1 reranker when multiple candidates compete (in both Search and the Upload Picker). Non-sensitive indexed documents also carry local EmbeddingGemma meaning vectors, so a phrase such as “apartment stuff” can surface a lease even when the phrase never appears in the file. The existing filename, metadata, content, and d1 ranking pipeline remains in place; meaning matches add recall alongside it. Date filters use modification time. The list shows up to 40 matches. An empty query shows recent files.

Use ↑ and ↓ to select, Return to open, Command–Return to reveal in Finder, and Command–Y to preview. Space previews after navigating with the arrow keys. Escape exits preview or closes search. No Accessibility permission is required for the shortcut.

### First launch

Kondo uses `LiquidAI/d1-2B-GGUF` (`d1-2B-Q4_K_M.gguf`, downloaded on first launch into `~/Library/Application Support/Kondo/models/`) served locally by `llama-server`'s `/v1/systemone` endpoint. Semantic search uses `ggml-org/embeddinggemma-300M-qat-q4_0-GGUF` (278 MB) through the same local server binary. The `mmproj-d1-2B-Q8_0.gguf` vision adapter (about 200 MB) is fetched automatically the first time Kondo needs to look at an image.

Setup downloads about 1.4 GB once. You can start searching before it finishes. Keep Kondo running to organize files that arrive while setup is in progress. Kondo retries network failures automatically. To retry manually, go to **Settings → Downloads**.

To notarize `Kondo.dmg` for public distribution:

```bash
xcrun notarytool submit macos-app/dist/Kondo.dmg --keychain-profile "AC_PASSWORD" --wait
xcrun stapler staple macos-app/dist/Kondo.dmg
```

---

## 2. Developer CLI (`kondo` / `dm`)

This is the development harness for the native app, kept for scripting, CI, and the fast test suite. For day-to-day use, install Kondo.app above. Powered by `LiquidAI/d1-2B-MLX-4bit` (`mlx-vlm`) on Apple Silicon. Both `kondo` and `dm` invoke the same CLI.

### Quick Start

```bash
# 1. Install dependencies (Python 3.12 via uv)
uv sync --python 3.12 --extra dev

# 2. Run interactive onboarding (choose tagging/folder mode and rename policy)
uv run kondo init ~/Downloads

# 3. Or try a safe dry-run demo in ./sample_downloads
uv run kondo demo ./sample_downloads
```

### Finder Tags & Smart Folders

```bash
# Dry-run or apply multi-label Finder Tags without moving files
# (scan classifies only files not yet reviewed; add --rescan to re-evaluate everything)
uv run kondo scan ~/Downloads --mode tags
uv run kondo scan ~/Downloads --mode tags --apply
uv run kondo scan ~/Downloads --mode tags --rescan

# Inspect Finder Tags on files or find matches for a label
uv run kondo tags list ~/Downloads
uv run kondo tags find ~/Downloads Resumes

# Generate Spotlight Smart Folders (.savedSearch) scoped to ~/Downloads
uv run kondo tags smart-folders ~/Downloads

# Undo the last operation
uv run kondo undo ~/Downloads
```

### Browser Upload Picker & macOS Accessibility

```bash
# Test upload prediction directly from the CLI
uv run kondo predict-upload --dir ~/Downloads --button "Upload Resume" --window "Apply - Greenhouse"

# Build signed UploadPickerHelper.app and open macOS Accessibility settings
uv run kondo picker grant

# Install the background helper as a login LaunchAgent (no menubar icon by default; pass --menubar to show one)
uv run kondo picker install ~/Downloads
uv run kondo picker status
```

### Background Mode (On-Demand via macOS `launchd`)

A development pattern for headless machines and experiments. The Kondo.app product handles background watching itself. Rather than keeping Python and MLX weights resident in RAM, `kondo agent` uses macOS `launchd` `WatchPaths` (0 MB idle RAM):

```bash
# Snapshot existing ~/Downloads files without moving anything
uv run kondo baseline ~/Downloads

# Check for newly added files once
uv run kondo process-new ~/Downloads --apply

# Install the background LaunchAgent (dry-run by default; add --apply for automatic tagging/moves)
uv run kondo agent install ~/Downloads --apply
uv run kondo agent status ~/Downloads
uv run kondo agent logs
uv run kondo agent uninstall
```

### Default Taxonomy (16 Categories)

`Resumes`, `Books & Papers`, `Photos`, `Screenshots`, `Design & Assets`, `Media & Recordings`, `Receipts & Bills`, `Finance & Legal`, `Dev & Config`, `Dev Docs & Specs`, `Data & Datasets`, `Calendar & Travel`, `Documents`, `Archives`, `Installers`, and `Review` (`other`).

```bash
# View or generate an editable ~/.config/downloads-manager/folders.toml
uv run kondo taxonomy show
uv run kondo taxonomy init
```

---

## Tests

```bash
# Native Swift tests (KondoCore)
cd macos-app && swift test

# Python CLI fast unit tests (mock decision engine)
uv run pytest -m "not integration"

# Python CLI end-to-end integration test with real LiquidAI/d1-2B-MLX-4bit weights
uv run pytest -m integration -s
```

### On-device document index

Kondo builds profiles when it classifies new downloads. In **General → Document index**, use **Index Existing Files** to include older documents and images in the watched folder and immediate subfolders. This action leaves filenames, tags and locations unchanged. You can stop the job or clear the derived index.

Kondo uses extracted previews, OCR and images where available. In the local Application Support/Kondo/DocumentIndex folder it saves type and category decisions, confidence scores, a payment signal, evidence fingerprints, hashed search terms, and EmbeddingGemma meaning vectors. It skips term and meaning indexing for files identified as sensitive or developer configuration. Hashes and vectors are not encryption. The index contains no raw text, thumbnails, filenames or search history. The app invalidates entries on file replacement or changes to size or modification time. Run indexing again to refresh edited files that were not automatically organized.
