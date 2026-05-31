# 01 — Shared Drive support + `gxb` profile

## Why

`google-cli drive` currently only enumerates files in My Drive on `christian.genco@gmail.com`. We need to:

1. Read/download from **Shared Drives** (a.k.a. Team Drives) — folder IDs that start with `0A...` are Shared Drive roots, not regular folders, and the current `list_files` / `get_file` calls don't pass the flags Google requires to see them.
2. Authenticate as **`christian@gxb.vc`** instead of (or in addition to) the personal Gmail account, since the target Shared Drives live in the gxb.vc Workspace.

Immediate motivating use case: clone everything from `https://drive.google.com/drive/u/1/folders/0AKkeVClB1gbHUk9PVA` (and one other Shared Drive) locally, convert to markdown, and sync to the object storage bucket on `~/projects/taphealth-pipeline`.

## Scope

This plan covers **only** the CLI changes + reauth. The markdown conversion + sync to taphealth-pipeline is a follow-up.

---

## Part A — Shared Drive flags

All Drive v3 endpoints accept Shared-Drive-related parameters. Defaults are wrong for our needs; we want to always be Shared-Drive-aware.

### A1. Add Shared Drive params to every relevant Drive API call in `drive.rb`

Add these to every `@drive.list_files`, `@drive.get_file`, `@drive.create_file`, `@drive.update_file`, `@drive.copy_file`, `@drive.delete_file`, `@drive.export_file`, `@drive.create_permission`, `@drive.delete_permission`, `@drive.list_permissions` call:

- `supports_all_drives: true` — on every call (read and write).
- `include_items_from_all_drives: true` — on every `list_files` call.

For `list_files` only, when scoping to a specific Shared Drive:

- `corpora: 'drive'`
- `drive_id: <SHARED_DRIVE_ID>`

When listing across everything (the default `list` with no folder/drive scope), use:

- `corpora: 'allDrives'`

### A2. Add CLI flags

Add to the option parser for the relevant subcommands:

- `--drive-id ID` — Shared Drive ID. When passed, sets `corpora: 'drive'`, `drive_id: ID`. Applies to `list`, `search`, `folders`.
- `--all-drives` — convenience; equivalent to `corpora: 'allDrives'` (the new default for `list` without folder/drive scope, so this is mostly explicit-intent).

`get`, `download`, `upload`, `mkdir`, `update`, `delete`, `copy`, `move`, `share`, `unshare`, `permissions` don't need new flags — they just need `supports_all_drives: true` baked in.

### A3. Add a `drives` subcommand

List Shared Drives the authenticated user has access to. Maps to `@drive.list_drives(page_size:, fields:, page_token:)`.

```
google-cli drive drives [--limit N] [--page-token TOKEN]
```

Output shape:

```json
{"ok":true,"data":{"drives":[{"id":"0A...","name":"...","created":"..."}]}}
```

### A4. Folder ID resolution gotcha

A Shared Drive root ID (`0A...`) **cannot** be used as `'<id>' in parents` in a query — Google rejects it. To list the contents of a Shared Drive root, use:

- `q: nil` (or just `trashed=false`)
- `corpora: 'drive'`
- `drive_id: 0A...`
- `include_items_from_all_drives: true`
- `supports_all_drives: true`

If the user passes `--folder-id 0A...`, detect it (starts with `0A`) and silently rewrite to `--drive-id` semantics. For normal sub-folder IDs (start with `1...`), `'<id>' in parents` still works fine — but we still need `corpora: 'drive'` + `drive_id:` to surface Shared Drive items.

Practical approach: if `--drive-id` is provided, pass it through; if `--folder-id` starts with `0A`, treat as drive id; if `--folder-id` is a normal id and `--drive-id` is also provided, scope to that drive.

### A5. Update help text + README/AGENTS.md/CLAUDE.md

- `drive.rb` help text: document `--drive-id` and `drives`.
- `~/tools/google-cli/AGENTS.md` and `~/tools/google-cli/CLAUDE.md`: add the new flag and subcommand under the `## drive` section, plus an example:
  ```bash
  google-cli drive drives
  google-cli drive list --drive-id 0AKkeVClB1gbHUk9PVA --limit 50
  ```
- `~/tools/google-cli/README.md`: mirror the same example.

### A6. Smoke test

After the patch:

```bash
google-cli drive drives
google-cli drive list --drive-id 0AKkeVClB1gbHUk9PVA --limit 5
google-cli drive get --id <one of the returned file ids>
```

All three must return `ok: true`. (Will fail before reauth in Part C if the current refresh token is for the wrong account — that's expected; do the patch first, then reauth, then re-run.)

---

## Part B — Multi-account / `gxb` profile

The current `.env` (`~/tools/.env`, symlinked into google-cli) has a single `GOOGLE_REFRESH_TOKEN` for `christian.genco@gmail.com`. We need to add a second refresh token for `christian@gxb.vc` without breaking the existing one.

### B1. Env var convention

Keep the existing vars as the default (gmail.com account). Add suffixed vars for additional profiles:

```
GOOGLE_REFRESH_TOKEN              # default — christian.genco@gmail.com
GOOGLE_REFRESH_TOKEN_GXB          # christian@gxb.vc
```

`GOOGLE_CLIENT_ID` / `GOOGLE_CLIENT_SECRET` are shared across profiles (same OAuth app).

### B2. `--profile` flag

Add a top-level `--profile NAME` flag to all five CLIs (`emails`, `calendar`, `drive`, `tasks`, `analytics`). When passed:

- Resolve `GOOGLE_REFRESH_TOKEN_#{NAME.upcase}` and use it instead of `GOOGLE_REFRESH_TOKEN`.
- Error clearly if the env var isn't set: `"No refresh token for profile '#{name}'. Set GOOGLE_REFRESH_TOKEN_#{NAME.upcase} in ~/tools/.env."`

Also support env var `GOOGLE_PROFILE=gxb` as a fallback so a shell session can set it once.

### B3. Where to wire it

In `lib/google_client.rb`, change `credentials(scopes)` to take an optional `profile:` kwarg (or read `ENV['GOOGLE_PROFILE']`):

```ruby
def self.credentials(scopes, profile: nil)
  profile ||= ENV['GOOGLE_PROFILE']
  suffix = profile ? "_#{profile.upcase}" : ''
  refresh_token = ENV["GOOGLE_REFRESH_TOKEN#{suffix}"] || ENV['GOOGLE_REFRESH_TOKEN']
  ...
end
```

Each service factory (`drive_service`, `gmail_service`, etc.) takes an optional `profile:` kwarg and passes it through. Each CLI's `initialize` reads `--profile` (or `ENV['GOOGLE_PROFILE']`) and passes it in.

Keep this minimal — don't refactor everything. Just thread the profile through.

### B4. README/AGENTS.md/CLAUDE.md updates

- Document `--profile gxb` under each section.
- Document the `GOOGLE_REFRESH_TOKEN_GXB` env var under `## Auth`.

---

## Part C — Reauthenticate as `christian@gxb.vc`

We don't currently have a script to mint a refresh token from this repo — the existing tokens were generated elsewhere. Add a one-shot script.

### C1. `script/authorize.rb`

Create `~/tools/google-cli/script/authorize.rb`:

- Uses `Google::Auth::UserAuthorizer` + an installed-app flow (loopback redirect on `http://localhost:8765`).
- Reads `GOOGLE_CLIENT_ID` / `GOOGLE_CLIENT_SECRET` from env (must exist in `.env`).
- Requests the **union** of all scopes used by the toolkit, so one token works across Gmail/Calendar/Drive/Tasks/Analytics:
  - `https://www.googleapis.com/auth/gmail.modify`
  - `https://www.googleapis.com/auth/gmail.send`
  - `https://www.googleapis.com/auth/calendar`
  - `https://www.googleapis.com/auth/tasks`
  - `https://www.googleapis.com/auth/drive`
  - `https://www.googleapis.com/auth/contacts.readonly`
  - `https://www.googleapis.com/auth/forms.body`
  - `https://www.googleapis.com/auth/analytics.readonly`
- Opens the consent URL in the browser (`open` on macOS).
- After consent, prints the refresh token to stdout with a copy-paste hint:

  ```
  Paste this into ~/tools/.env:

  GOOGLE_REFRESH_TOKEN_GXB=1//0g...
  ```

Run with:

```bash
cd ~/tools/google-cli
bundle exec ruby script/authorize.rb
```

### C2. OAuth client gotchas

- The existing `GOOGLE_CLIENT_ID` must be an **OAuth client of type "Desktop app"** for the loopback flow to work. If it's a Web client, the redirect URI needs to be added in the Google Cloud console: `http://localhost:8765/`.
- The Google Cloud project that owns the OAuth client must have **all the above APIs enabled** (Gmail, Calendar, Tasks, Drive, People, Forms, Google Analytics Data API). If `gxb.vc` Workspace consent screen is in "Testing" mode, `christian@gxb.vc` must be a listed test user.
- During consent: **pick `christian@gxb.vc`** when prompted, not the personal account.

### C3. Persist

Edit `~/tools/.env` to add `GOOGLE_REFRESH_TOKEN_GXB=...`. Then sync creds to other machines per `~/tools/sync.sh creds push`.

### C4. Verify

```bash
google-cli --profile gxb drive drives
```

Should list both Shared Drives the user has access to under `christian@gxb.vc`, including `0AKkeVClB1gbHUk9PVA`.

---

## Done criteria

- [ ] `google-cli drive drives [--profile gxb]` lists Shared Drives.
- [ ] `google-cli drive list --drive-id 0AKkeVClB1gbHUk9PVA --profile gxb` returns files.
- [ ] `google-cli drive download --id <file_id> --profile gxb` downloads a file from a Shared Drive.
- [ ] Existing personal-account commands (no `--profile`) still work unchanged.
- [ ] `script/authorize.rb` produces a usable refresh token for `christian@gxb.vc`.
- [ ] README / AGENTS.md / CLAUDE.md reflect the new flags and subcommand.

## Out of scope (next plan)

- Recursive folder/Shared-Drive tree clone (`drive clone --drive-id ... --output ./local-mirror`).
- Markdown conversion (pandoc / docx2md / pdf-to-md pipeline).
- Sync into the taphealth-pipeline object storage bucket.
- Airtable reconciliation.
