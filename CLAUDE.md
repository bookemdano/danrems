# DanRems

Dano's reminders app (iPhone, iPad, Mac Catalyst). Since 1.0.1 (2026-12-23) it keeps its own data on the home
server instead of Apple Reminders. Shared rules: `~/repos/CLAUDE.md`. Build and install: `claude-notes/mac.md`.

## How it fits together

- **Store:** Postgres schema `danrems` in `cc_log` on Lexapro (`server/schema.sql`): `items` and `completions`.
  Deletes are `deleted_at` tombstones so other devices hear of them.
- **Server:** `server/` (thin ASP.NET app, container `danrems` on Lexapro, port 5076, reached at
  `home.webuyhairandteeth.com/danrems`, home or Tailscale only). `GET /api/sync?since=`, `POST /api/push`
  (whole-row upsert, last write wins), `GET /api/version`. JSON keys are the column names. It stays dumb on
  purpose: a new column needs only the schema and the column lists in `Program.cs`. Deploy: `server/deploy.sh`.
- **App:** `Services/ItemStore.swift` keeps every row in a local file and syncs when it can reach the server, so
  the app works away from home. `Models/Item.swift` holds the rules. `Views/HomeView.swift` is the home screen.

## The rules that matter

- Kinds: safety, maintenance, cleaning, body (care of Dano himself; he dislikes "hygiene" and "grooming" as names), personal, money, other.
- Every item has a **kind**, and the kind decides what late means (`Item.standing`): safety is a must-do from its
  due day and nags; maintenance is due, then a must-do after its grace days (7 unless set); cleaning is never
  overdue and is ranked by staleness; body is due but never a must-do and has its own home section; anything tied to the calendar or to a time is a must-do on its day.
- Home shows only today: Must do, Today's chores (the stalest cleaning up to a daily points budget; an item with no
  points counts as 1), Due. Everything else is under All Items.
- Outdoor items with no season months sleep December to February.
- Dates stay as the server's text in `Item` so a row goes back exactly as it came.

## Gotchas

- claude.ai reads and changes reminders through the DanHome connector (`DanoLib/DanHomeMCP/RemTools.cs`, since
  2026-12-24), which talks to this server like a device. It holds a C# port of `Item.complete`, `Item.standing` and
  `snapping`: when those rules change in `Models/Item.swift`, change them there too and redeploy DanHomeMCP.

- The `.xcodeproj` is kept by hand; `project.yml` is stale. Don't run `xcodegen`: add new files to
  `project.pbxproj` yourself.
- `server/import_backup.py` loaded the Apple Reminders backup once (2026-12-23). Don't rerun it with `--push`: it
  overwrites rows edited since. The kinds it set are a keyword first pass.
- The old Apple Reminders screens (`ContentView`, `ReminderService`, the `#tag` notes) are still in the app under
  More, for the backup and archive tools. The originals sit in the "Archive Reminders" list with their date and
  repeat in a `#was` notes line.
- Catalyst is sandboxed: the server calls need `com.apple.security.network.client` in the entitlements.
