# google-cli

Ruby CLIs for Gmail, Calendar, Drive, Tasks, Analytics. All output JSON.

```bash
google-cli <emails|calendar|drive|tasks|analytics> <command> [options]   # "gmail" is an alias for "emails"
```

## emails

**Every email from `send` and `reply` ends with "Sent from my agent 🤖"** (gray footer in HTML; no opt-out, never doubled). This marks it as agent-written, like the 🤖 prefix in slack-cli and imessages-cli. Do not add it yourself. Drafts get no footer, because Christian reviews and sends those.

**Reply recipients:** `reply` goes to the sender (to the original recipients when you replied to a message you sent yourself, as Gmail does). `--cc` and `--bcc` take comma-separated addresses; one already in To or Cc is not added again (case-insensitive). `--bcc` works (older versions left the Bcc header out of the raw message). To let Christian review first, use `draft --id` and send from Gmail.

**Message-ID and task header:** `send` and `reply` set the RFC Message-ID themselves (`<gxb-RANDOM@sender-domain>`), then read the sent copy back to check that Gmail kept it. The output holds `message_id`, `id` (Gmail message id), `thread` (Gmail thread id) and `message_id_confirmed`. If Gmail changed the id, `message_id` is the one on the sent copy, `message_id_set` is ours, and `warning` says so. If the read-back fails the mail is still sent: `message_id_confirmed` is false and `warning` says why. `--task ID` adds the header `X-GXB-Task: ID` (task number, digits only; a leading # is dropped). It never changes the subject or the body.

**Recording on the task:** with `--task ID`, after a successful send the CLI runs `tasks-cli --profile email-recorder:gmail emails record ID ...` with the Message-ID read back from the sent copy (never the one we set: if the read-back failed, nothing is recorded), the Gmail message id, the thread id and the recipient DOMAINS (never addresses). The output gets `task_record`: `{recorded:true,id}` or `{recorded:false,warning}`. A record failure prints `Warning: ...` on stderr and never fails the send. `GXB_TASKS_CLI` names another tasks-cli program (tests use a fake).

```
google-cli emails <command> [options]

list       [--label LABEL] [--q QUERY] [--limit N] [--page-token TOKEN]
starred    [--limit N] [--page-token TOKEN]
search     (alias for list --q)
get        --id ID
headers    --id ID   # only Message-ID, In-Reply-To, References, From, To, Cc, Date, Authentication-Results, X-GXB-Task; never a body, subject, snippet or file name
thread     --id THREAD_ID
send       --to ADDR --subject SUBJ [--text TEXT] [--html HTML] [--cc CC] [--bcc BCC] [--attachment PATH ...] [--file PATH ...] [--task ID]
reply      --id ID [--text TEXT] [--html HTML] [--cc CC] [--bcc BCC] [--attachment PATH ...] [--file PATH ...] [--task ID]  # stays in the thread
draft      --id ID [--text TEXT] [--html HTML]           # reply draft
draft      --to ADDR --subject SUBJ [--text TEXT] [--html HTML] [--cc CC] [--bcc BCC]  # new draft
drafts list  [--limit N] [--page-token TOKEN]
drafts send  --id DRAFT_ID
delete-draft --id DRAFT_ID
star       --id ID
unstar     --id ID
read       --id ID
unread     --id ID
archive    --id ID
trash      --id ID
attachment --message-id ID --attachment-id ID [--output PATH]
labels     [--list] [--create NAME]
```

```bash
google-cli emails list --limit 10
google-cli emails list --q "from:alice is:unread"
google-cli emails get --id 18f1a2b3c4d5e6f7
google-cli emails send --to "bob@x.com" --subject "Hi" --text "Hello"
google-cli emails send --to "bob@x.com" --subject "Files" --text "See attached" --attachment ./file.pdf --attachment ./notes.txt
google-cli emails reply --id 18f1a2b3c4d5e6f7 --text "Thanks"
google-cli emails reply --id 18f1a2b3c4d5e6f7 --text "Adding Dan" --cc "dan@x.com" --attachment ./notes.txt
google-cli emails archive --id 18f1a2b3c4d5e6f7
```

## calendar

```
google-cli calendar <command> [options]

list       [--from DATETIME] [--to DATETIME] [--q QUERY] [--limit N] [--calendar-id ID] [--page-token TOKEN]
search     (alias for list --q)
get        --id ID [--calendar-id ID]
create     --summary TITLE --start DATETIME --end DATETIME [--all-day] [--description DESC] [--location LOC] [--attendees EMAILS] [--calendar-id ID]
update     --id ID [--summary TITLE] [--start DATETIME] [--end DATETIME] [--all-day] [--description DESC] [--location LOC] [--attendees EMAILS] [--calendar-id ID]
delete     --id ID [--calendar-id ID]
calendars
freebusy   --from DATETIME --to DATETIME [--calendars IDS]
quick-add  --text TEXT [--calendar-id ID]
```

```bash
google-cli calendar list
google-cli calendar list --from "2025-03-01" --to "2025-03-31"
google-cli calendar create --summary "Standup" --start "2025-03-15T09:00:00" --end "2025-03-15T09:30:00"
google-cli calendar quick-add --text "Dentist Friday 2pm"
google-cli calendar freebusy --from "2025-03-15T00:00:00" --to "2025-03-16T00:00:00"
```

## drive

```
google-cli drive <command> [options]

drives      [--limit N] [--page-token TOKEN]
list        [--q QUERY] [--limit N] [--folder-id ID] [--drive-id ID] [--page-token TOKEN]
search      --q QUERY [--limit N] [--drive-id ID] [--page-token TOKEN]
folders     [--limit N] [--drive-id ID] [--page-token TOKEN]
get         --id ID
download    --id ID [--output PATH] [--export-format FMT]
upload      --path PATH [--name NAME] [--folder-id ID] [--mime-type TYPE]
create      --name NAME [--folder-id ID] [--mime-type TYPE]
mkdir       --name NAME [--folder-id ID]
update      --id ID [--name NAME] [--description DESC]
delete      --id ID
copy        --id ID [--name NAME] [--folder-id ID]
move        --id ID --folder-id ID
share       --id ID (--email ADDR | --anyone) [--role ROLE]
unshare     --id ID --permission-id PID
permissions --id ID
```

Export formats: `txt`, `pdf`, `docx`, `html`, `csv`, `xlsx`, `pptx`

Shared Drives (Team Drives): all calls are Shared-Drive-aware by default. Use `drives` to list available Shared Drives, and `--drive-id` to scope `list` / `search` / `folders` to one. A `--folder-id` starting with `0A` (a Shared Drive root) is auto-treated as `--drive-id`.

```bash
google-cli drive drives
google-cli drive list --drive-id 0AKkeVClB1gbHUk9PVA --limit 50
google-cli drive list --limit 10
google-cli drive search --q "quarterly report"
google-cli drive download --id FILE_ID --export-format pdf --output report.pdf
google-cli drive upload --path ./doc.pdf --folder-id FOLDER_ID
google-cli drive share --id FILE_ID --email "bob@x.com" --role writer
```

## tasks

```
google-cli tasks <command> [options]

lists
list       [--list-id ID] [--show-completed] [--limit N]
get        --id ID [--list-id ID]
create     --title TITLE [--list-id ID] [--notes NOTES] [--due DATE] [--parent ID]
update     --id ID [--list-id ID] [--title TITLE] [--notes NOTES] [--due DATE] [--status STATUS]
complete   --id ID [--list-id ID]
delete     --id ID [--list-id ID]
```

```bash
google-cli tasks lists
google-cli tasks list --show-completed
google-cli tasks create --title "Buy milk" --due "2025-03-15"
google-cli tasks complete --id TASK_ID
```

## analytics

```
google-cli analytics <command> [options]

metadata      [--property ID] [--filter TEXT]
report        --metrics METRICS [--dimensions DIMS] [--start DATE] [--end DATE] [--limit N] [--order-by METRIC] [--filter-dim DIM] [--filter-values VALS] [--property ID]
realtime      [--metrics METRICS] [--dimensions DIMS] [--limit N] [--property ID]
overview      [--days N] [--property ID]
pages         [--days N] [--limit N] [--property ID]
sources       [--days N] [--limit N] [--property ID]
conversions   [--days N] [--limit N] [--property ID]
ads           [--days N] [--limit N] [--property ID]
```

All commands accept `--property ID` or use `GA4_PROPERTY_ID` env var. Date args accept: `NdaysAgo`, `yesterday`, `today`, `YYYY-MM-DD`.

```bash
google-cli analytics overview --days 7 --property 5262200068
google-cli analytics pages --days 30 --limit 10
google-cli analytics sources --days 7
google-cli analytics report --metrics sessions,users --dimensions date --start 30daysAgo
google-cli analytics realtime --dimensions country
google-cli analytics metadata --filter "session"
google-cli analytics ads --days 14
```

## Auth

Requires `.env` with `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`, `GOOGLE_REFRESH_TOKEN`.

Analytics also requires `GA4_PROPERTY_ID` (the numeric GA4 property ID) and the OAuth token must include the `analytics.readonly` scope.

### Profiles (multi-account)

Every subcommand accepts a top-level `--profile NAME` flag (or set `GOOGLE_PROFILE=name` in the shell). It resolves to `GOOGLE_REFRESH_TOKEN_<UPCASE>` in `.env`, falling back to the default `GOOGLE_REFRESH_TOKEN` when no profile is given. `GOOGLE_CLIENT_ID` / `GOOGLE_CLIENT_SECRET` are shared across profiles.

```
GOOGLE_REFRESH_TOKEN          # default (christian.genco@gmail.com)
GOOGLE_REFRESH_TOKEN_GXB      # christian@gxb.vc
```

```bash
google-cli --profile gxb drive drives
google-cli --profile gxb drive list --drive-id 0AKkeVClB1gbHUk9PVA
GOOGLE_PROFILE=gxb google-cli emails list --limit 5
```

### Minting a refresh token

```bash
cd ~/tools/google-cli
bundle exec ruby script/authorize.rb --profile gxb
```

Opens a browser for consent, captures the loopback redirect, and prints the `GOOGLE_REFRESH_TOKEN_GXB=...` line to paste into `~/tools/.env`. Requests the union of Gmail / Calendar / Drive / Tasks / People / Forms / Analytics scopes so one token works everywhere. Pick the right account at the consent screen.
