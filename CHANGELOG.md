# Changelog

All notable changes to this project are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.6.2] — 2026-12-11

### Fixed
- **Claude Desktop 19 no longer moves the sidebar to the right on Hebrew/Arabic
  Windows.** Starting with v19.9903.0, Claude mirrors its whole frame when the app
  locale is `ar`, `fa`, `he`, `iw` or `ur`. Chromium takes that locale from the
  Windows language list, so a machine with Hebrew listed first runs Claude with
  `--lang=he` even when the interface language is English. `force-ui-direction=ltr`
  only un-mirrors the main process; the interface itself still flips. The main entry
  now also gets `lang=en-US`, which keeps the frame left-to-right while the payload
  keeps directing Hebrew text per block. Re-run the installer to apply it to an
  already patched Claude.

## [0.6.1] — 2026-08-03

### Fixed
- **The watcher no longer mistakes a HALF-PATCH for a finished one — the bug that
  silently killed Cowork and every scheduled task.** A patch has two byte-level halves
  that must both land: the RTL payload in `app.asar`, **and** `claude.exe` fuse-flipped
  **and re-signed** so `cowork-svc` still trusts it. If a quiet/staged re-patch failed
  in Phase 3 (cert/re-sign) and a reopened Claude re-locked the files, the rollback
  could not revert the already-injected asar — stranding the app half-patched: asar
  marker present, but `claude.exe` carrying a broken signature (fuse flipped ⇒
  `HashMismatch`, never re-signed). `cowork-svc` then rejects the client via
  `WinVerifyTrust` (`signature verification failed: client executable is not signed`),
  the Cowork VM never starts (`RPC pipe closed`), and **every VM-hosted scheduled task
  silently stops firing** — all while the asar marker still says "patched". The
  watcher's health check was asar-marker-only (`Test-AsarPatched`), so it saw the
  marker, declared "nothing to do", and the broken state became **permanent**.
  - New `Test-PatchHealthy`: healthy = asar patched **and**, where `cowork-svc` exists,
    `claude.exe` carries **our** signature. The check keys on signer identity, which
    separates all three states in one call with no extra I/O — the original Anthropic
    signature is CA-issued (`Issuer` = DigiCert ≠ `Subject`) while ours is self-signed
    (`Issuer` = `Subject`):
    | `claude.exe` state | Verdict |
    | --- | --- |
    | `Valid`, `Issuer` = `Subject` | patched and re-signed — the exe half landed |
    | `Valid`, `Issuer` ≠ `Subject` | pristine — the exe half is **absent** |
    | `HashMismatch` / `NotSigned` | modified but never re-signed — the exe half **broke** |
  - This closes **both** stranded states, not just the one that bit. The second is worse
    and was equally invisible: if a rollback restores a pristine `claude.exe` but cannot
    revert the patched asar, the ASAR-integrity fuse is back **on** over a modified asar
    and **Claude will not launch at all** — yet the old marker-only check called it
    "patched, nothing to do".
  - The auto-watcher (case B), the staged pre-patch check (case A), and the quiet-mode
    early-return guard in `Install-Patch` all now gate on health, not the bare marker.
  - New **case B2**: a detected half-patch is repaired like an unpatched one — never
    force-kill a running Claude (notify + heal on next close); when Claude is closed,
    re-run the full patch to re-sign `claude.exe` and restore the cert dance.
  - **The cardinal rule still holds.** A quiet rollback blocked by a re-locked
    `claude.exe` does **not** force-close the running Claude to finish the job — it logs
    the stranded state loudly and lets the next tick after Claude is closed repair it,
    which the completed health check now guarantees. The real failure reason is written
    to `watcher.log` (it was previously discarded in quiet mode).
  - **No new background cost.** `Get-AuthenticodeSignature` hashes the entire ~222 MB
    `claude.exe` (measured: ~6.2 s), so the 5-minute watcher tick memoizes the verdict
    against `(path, length, LastWriteTimeUtc)` and re-hashes only when one moves. A warm
    tick measures the same as before this change. Read-only modes never use the cache and
    write nothing, preserving the "`-Status`/`-Verify` never modify anything" contract.
  - `-Status` / `-Verify` now name the actual failure mode (`Valid (signed by the RTL
    certificate)` · `Valid (PRISTINE, CA-signed; the claude.exe half of the patch is
    absent)` · `HashMismatch (…the Cowork VM will refuse it -> run -Repatch)`) and both
    report a `healthy` line, so a half-patch is visible instead of hidden behind the marker.

### Fixed (also)
- **Watcher back-off cooldown was off by the machine's UTC offset.** `Set-Fail` stamps UTC
  round-trip (`'o'`, trailing `Z`), but a bare `[datetime]` cast converts that to **local**
  time (`Kind=Local`); subtracting it from a UTC "now" skewed the elapsed hours by the local
  offset (measured here: **−3 h**, silently stretching the 6 h cooldown to 9 h). All three
  back-off sites now share `Get-FailAgeHours`, which parses with `RoundtripKind`.

## [0.6.0] — 2026-07-17

### Added
- **Hebrew/Arabic RTL now also flips the chat inside Claude Design.** The sidebar
  "Claude Design" surface is a bare Electron `BrowserWindow` that loads a **remote
  claude.ai** page with **no preload**, so none of our renderer bundles ran in it —
  which is why its chat stayed LTR. `inject.mjs` now gives that one window **our own
  preload** (`rtlDesignPreload.js`, which is the RTL payload verbatim) via a
  **fail-soft**, string-anchored edit (keyed to the stable
  `setDesignWindowNavigationHandlers` literal, never a minified identifier). The
  preload runs main-frame-only, so it flips the **chat** while leaving the
  cross-origin design-canvas **artwork** iframe untouched. A missed anchor on a
  future build degrades to "no RTL in Design", never a broken install. Verified live
  in the real app: the Design chat reads right-to-left.

### Fixed
- **The staged pre-patch now actually lands (0.5.0 shipped it, but a lock-test bug
  made it bail every time).** `Test-AsarLocked` opened the file for **ReadWrite**,
  which a freshly-staged `WindowsApps` folder's ACL denies **before** `Grant-Write`
  takes ownership — so an unlocked-but-not-yet-owned staged folder was misreported as
  "locked (activating)" and skipped. It now opens **read-exclusive** (read is
  ACL-allowed), so a failure is a genuine sharing violation (a running process) and a
  pure ACL denial is correctly treated as *not* locked. Verified end-to-end: update
  `1.22209.0.0` was pre-patched while the old version kept running, and RTL (chat
  **and** Design) was live the instant the update was applied — no kill, no click.

### Changed
- **The watcher now also fires on an event trigger, not just a 5-minute poll.** A
  `MSFT_TaskEventTrigger` on `AppXDeploymentServer/Operational` (EventID 658 +
  400) fires `patch.ps1 -Auto` within ~1–2s of a new version being staged. This
  corrects the 0.5.0 assumption that the staging window is hours long: it is
  **incidental** — as short as **~4 seconds** on an awake machine (the "~3h" seen
  once was almost entirely Modern Standby sleep) — so a 5-minute poll can miss it.
  The poll + logon triggers remain as self-healing backstops.

## [0.5.0] — 2026-07-14

> Correction (see 0.6.0): the staging window is **incidental, not structural** —
> often only seconds on an awake machine, not the hours implied below. The 0.6.0
> event trigger + read-exclusive lock-test are what make the pre-patch reliable.

### Added
- **RTL now re-applies after a Claude update with no force-kill, no icon, and no
  click — by pre-patching the STAGED update before it activates.** MSIX delivers a
  Claude update via "deferred registration": the entire new version is written to a
  fresh `WindowsApps\Claude_<newver>\` folder and activation is deferred until Claude
  next restarts — often hours later (verified ~3h on a real machine). During that
  window the new folder is complete and **unlocked** (the old version is what runs),
  so the watcher pre-patches it in place while the running Claude is left completely
  untouched. When the user later applies the update, Claude boots straight into an
  already-RTL build. This is the always-on-machine answer that plain "re-apply on
  next close" never solved, and it is done without ever killing a running Claude.
- **`Find-StagedClaudeUpdate`** discovers the staged version three ways for
  robustness: `Get-AppxPackage -AllUsers`, a direct `WindowsApps` folder scan, and —
  most reliably — reading the `AppXDeploymentServer/Operational` event log (readable
  without elevation, and it names the exact folder so we can reach that one known
  path even when listing the protected directory is blocked).
- **`Install-Patch -Staged`** patches a downloaded-but-not-yet-activated folder: it
  touches no running process or service (Stop/Start-ClaudeStack and the cert-dance
  are `-Staged`-aware), and it does not purge the running version's code-signing
  cert. A settle guard skips a folder MSIX may still be writing; any failure rolls
  the staged folder back to pristine so it still launches cleanly (just without RTL).

- **Event-driven trigger** so a staged update is caught in ~1-2s, not up to 5 min
  later. The watcher now also fires on `AppXDeploymentServer/Operational` EventID
  658 (deferred-registration) + 400 (Add/Register finished) via a CIM
  `MSFT_TaskEventTrigger`, alongside the logon + 5-min backstops. The MSIX
  stage->activate gap has no OS timeout and can be a few seconds, so a poll alone
  is guaranteed to miss the fast path.

### Fixed
- **The staged pre-patch actually lands now** (verified end-to-end on a real update:
  1.21459.3.0 -> 1.22209.0.0 pre-patched while running, RTL live the instant the
  user applied the update, cert store converged to one, Cowork intact). The blocker
  was `Test-AsarLocked`: it opened the file for **ReadWrite**, which a fresh staged
  folder's ACL denies *before* `Grant-Write`, so an unlocked-but-not-yet-owned staged
  folder was misreported as "locked (activating)" and every pre-patch bailed. It now
  opens **Read-exclusive** (read is ACL-allowed on WindowsApps, so a failure is a
  genuine sharing violation, not an ACL artifact) and treats `UnauthorizedAccess` as
  not-locked. The `app.asar` is the reliable "is it running" signal; a running
  `claude.exe` keeps no conflicting handle, so callers key on the asar.

### Changed
- The auto-watcher's tick order is now: (A) pre-patch a staged update, (B) if the
  active build is already patched do nothing and converge the cert store back to
  **one** cert, (C) if the active build is unpatched but running, notify once and
  wait (never force-kill), (D) if it is closed, quiet in-place re-patch.

### Removed
- The Desktop "Restore Claude Hebrew RTL" shortcut. The staging pre-patch makes a
  manual restore button unnecessary; the toast remains only as a fallback notice for
  the rare case the staging window is missed.

## [0.4.11] — 2026-07-13

### Fixed
- **A Hebrew table column full of English terms now right-aligns uniformly.** In
  an RTL table, a column of Hebrew sentences peppered with English technical
  terms ("Firestore", "deploy", "ALL-PASS") was **character-majority English**,
  so the per-column alignment left it hugging the **left** — header and all rows
  — while the neighbouring Hebrew column looked correct. Column alignment is now
  decided by the **reading direction of the column's data cells** (first-strong),
  not raw character count: a column with any Hebrew-reading cell is a Hebrew
  column and right-aligns **uniformly** (including its English-first cells and
  its header), while a column of purely English data still stays left. Verified
  in a real browser with the exact reported table (every blocker-column cell now
  right; the owner column and English-only tables unchanged).

## [0.4.10] — 2026-07-13

### Fixed
- **RTL no longer reverts a split second after it applies.** A React re-render
  (e.g. when re-opening a conversation) strips the `dir`/`data-rtl-*` attributes
  we set, undoing the RTL — and because the observer only watched added nodes and
  text, and `processTable` skipped re-work on an unchanged content fingerprint,
  the fix was applied once and never re-applied, so it stayed reverted. Now the
  MutationObserver also watches our attributes (`attributeFilter`) and re-applies
  when one is **removed** by a re-render (it ignores our own writes, so there is
  no loop), a stripped cell attribute re-runs `processTable` at the table level,
  and `processTable` no longer short-circuits on the content fingerprint. All
  attribute writes are now guarded (write only on change) to keep this free and
  loop-safe. Verified in a real browser: after a simulated full attribute strip,
  the table/cells self-heal within the settle window and then stay stable (no
  flicker loop); all other surfaces unchanged.

## [0.4.9] — 2026-07-13

### Fixed
- **Hebrew table cells no longer hug the left.** When a table did not flip to
  `dir="rtl"`, its cells kept `direction: ltr`, so a Hebrew cell's
  `text-align: start` resolved to **left** (`unicode-bidi: plaintext` sets the
  content order but not the `direction` property). `processTable` now sets an
  **explicit `dir` on every cell** from its column's direction (`rtl`/`ltr`, or
  `auto` for a mixed column), so each cell aligns correctly and uniformly per
  column, independent of the table's own direction. A CSS safety net also forces
  the **descendants** of a directional cell to follow it, in case the app wraps
  cell content in a child that carries its own `text-align` (e.g. a Tailwind
  `text-left`). Verified in a real browser: Hebrew cells right, English cells
  left, wrapped content forced to follow, English-only tables untouched.

## [0.4.8] — 2026-07-13

### Security
- **No private key is ever left in the Trusted Root store.** Even with the 0.4.7
  purge, the cert that landed in `LocalMachine\Root` still reported
  `HasPrivateKey = True`: adding the key-bearing certificate to Root makes Windows
  persist its own copy of the key there, which survived the `My`-store key wipe —
  leaving a usable "Anthropic, PBC" signing key trusted machine-wide. Now only a
  **public-only copy** (rebuilt from the certificate's raw bytes) is added to
  Root; signing still uses the private key from the `My` store, whose key is then
  deleted. Verified that a raw-bytes copy has `HasPrivateKey = False` with the
  same thumbprint (so the signature still chains to a trusted root).
- `-CleanCerts` is now safe on a live install: it keeps the certificate that
  currently signs `claude.exe` (removing it would break `cowork-svc` verification)
  and purges only the leftovers.

## [0.4.7] — 2026-07-10

### Security
- **Stop accumulating self-signed "Anthropic, PBC" certificates.** `Remove-RtlCerts`
  was only called on rollback/restore, so every *successful* install/update minted
  a new self-signed cert in the Trusted Root store and left the previous ones
  behind (a user found 20). Now every install purges all prior Claude RTL certs
  **before** minting the new one, so exactly one exists at a time. `Remove-RtlCerts`
  also **deletes the private-key container** (previously `Remove-Item` orphaned the
  CNG key on disk) and now catches certs that lost our FriendlyName by matching a
  self-signed cert with an Anthropic-cloned subject — while sparing the real,
  CA-issued Anthropic certificate and unrelated certs (verified against mock
  certs). Added `-CleanCerts` to purge leftovers without a full install, and a
  `RTL certs:` count line in `-Status`.

## [0.4.6] — 2026-07-10

### Fixed
- **Tables heavy on English terms now flip too.** A Hebrew check/result table
  packed with English technical terms ("package.json", "build", "node", …) was
  character-majority English, so its column ORDER stayed LTR (the first Hebrew
  column stayed on the left and the whole table read the wrong way). The table
  direction is now decided the same context-aware way as lists: the cells' own
  majority, else a per-**column** vote (Hebrew columns vs English columns), else
  the surrounding Hebrew context (a preceding heading / the parent message).
  A table with no Hebrew at all always stays LTR. The context helper
  (`surroundingIsRtl`) is now shared by the list and table passes. Verified in a
  real browser: a Hebrew table whose characters are majority-English now flips
  its column order (the Hebrew label column moves to the right) while a
  pure-English control table stays LTR.

## [0.4.5] — 2026-07-10

### Fixed
- **Hebrew lists that are heavy on English terms now flip too.** 0.4.4 only
  caught lists whose raw character majority was Hebrew; a Hebrew instructional
  list packed with English terms ("Install RTL", "watcher", "mutex", …) is often
  majority-English by character count and stayed LTR. `listIsRtl` now decides
  with several signals, in order: the list's own majority, a per-item vote, the
  direction of the **preceding intro sentence**, and finally the surrounding
  block — so an English-term-heavy list that follows a Hebrew sentence flips RTL.
  A list with **no Hebrew at all** is still always left LTR. Verified in a real
  browser with a 13-Hebrew / 121-English-character list (now uniformly right)
  next to a pure-English control list (stays left).

## [0.4.4] — 2026-07-10

### Fixed
- **Hebrew lists now flip uniformly.** A list item that opened with a number or
  an English term (e.g. "7 (Disable auto re-patch) — …") stayed left-aligned
  while its Hebrew siblings went right, so an ordered list looked half-flipped.
  A list item's direction is now resolved from the **whole list** (a strong-char
  RTL majority across all items), not just the item's own first-strong character,
  so number/English-opener items align RTL with their siblings. English-majority
  lists are left untouched. Because the base `unicode-bidi: plaintext` rule
  otherwise defeats an explicit `dir` on such an item, forced-RTL items get a
  `data-rtl-litem` marker whose CSS (`unicode-bidi: isolate; direction: rtl;
  text-align: right`) makes the RTL actually win while keeping embedded English
  runs readable. Verified in a real browser (Hebrew list uniform right, English
  list stays left, all other surfaces unchanged).

## [0.4.3] — 2026-07-10

### Fixed
- **Concurrency: the patch could end up UNPATCHED even when it "succeeded".** An
  interactive install briefly closes Claude, which wakes the watcher; the two
  then ran at the same time and stepped on each other (one runs
  `Restore-FromBackups`/unpatch while the other injects), so the asar was left
  without the payload despite both reporting success. Diagnosed live on a machine
  that had updated to 1.20186 and kept reverting. Fixes:
  - A **cross-process mutex** (`Global\ClaudeRtlPatchLock`) serializes all patch
    operations — exactly one at a time. The watcher yields immediately if a patch
    is already running (logged as a defer, not a failure); an interactive install
    waits for the other to finish.
  - Under the lock the watcher **re-checks** whether RTL is already present and
    bails if so, so it can never undo a patch another run just applied.
  - An interactive install now **pauses the watcher scheduled task** for the
    duration of the patch as a second layer of protection.

## [0.4.2] — 2026-07-08

### Fixed
- **The auto re-patch no longer interrupts you.** The previous watcher
  force-closed and relaunched Claude to re-apply RTL after an update — and every
  failed attempt closed it too (its own `watcher.log` showed ~5 restarts in one
  day on a daily-update beta channel). It now follows the mature reference
  watcher's discipline and **never force-kills a running Claude**:
  1. a **read-only** marker scan of `app.asar` decides if RTL is already present
     (never opens Claude for write, never stops anything);
  2. if RTL is missing but Claude is **running** the new version, it **defers**
     and retries — RTL re-applies the next time Claude is closed and reopened;
  3. only when Claude is **closed** does it patch, **quietly** (`-NoStop`):
     touching only the background service, never launching the UI.
  Every internal force-kill path (`Stop-ClaudeStack`, the Phase-2 fuse loop, and
  the Phase-3 re-sign loop) is now gated so the quiet path cannot close a Claude
  the user opened mid-patch.

## [0.4.1] — 2026-07-06

### Added
- **RTL for the "ask" question boxes.** The multiple-choice elicitation widgets
  (`<form class="elicit">`) now mirror to RTL when the question is Hebrew: a new
  `processElicit` pass sets `dir="rtl"` on the widget so choice pills flow from
  the right and the question/footer align correctly. The decision is made from
  the question text (not the English button labels), only ever touches a `dir`
  we set, and leaves English question boxes LTR. Verified in a real browser
  (Hebrew box mirrors, pills flow right-to-left; English box unchanged) and that
  the existing message/sidebar/code behaviour is untouched.

## [0.4.0] — 2026-07-06

### Added
- **Global RTL across the whole app.** A new `processContainers` pass extends
  RTL beyond the chat bubble to every generic text container — sidebar chat
  titles, section labels, menu items, buttons, tab labels, dialogs. It tags only
  true text leaves that actually carry RTL, and the CSS applies
  `unicode-bidi: plaintext` + `text-align: start`, which right-aligns Hebrew and
  leaves English LTR **without** changing the CSS `direction`, so icon+label flex
  rows are never reversed. Verified in a real browser (Hebrew titles hug right,
  English stays left, the flex icon stays put).

### Changed
- **Faster install.** `install.ps1` now fetches only the three files the patcher
  needs (`windows/patch.ps1`, `windows/inject.mjs`, `dist/payload.js`, ~100 KB)
  directly from GitHub instead of downloading the whole-repo zip and running the
  slow `Expand-Archive`.

### Fixed
- **Auto re-patch now actually fires after a Claude update.** The watcher never
  ran: its task was registered `-AtLogOn` only (so it missed updates applied
  while you were working) and pointed at the temp clone the installer extracts
  (which Windows later cleaned up). It now stages a durable copy of the runtime
  under `%ProgramData%\ClaudeRtl\app`, triggers at logon **and** every 5 minutes,
  and re-applies only when the installed version actually changed. A failure
  memory (max 3 attempts per version, then a 6-hour back-off, reset on a new
  version) prevents an unpatchable update from restarting Claude every 5 minutes.
  The task is also registered for the real interactive user and targets the
  newest package when versions briefly coexist during an update.
- **Silent watcher.** The auto re-patch check ran as `powershell.exe
  -WindowStyle Hidden`, which still flashed a console window every 5 minutes. It
  now runs through a `wscript` VBScript launcher that starts hidden from creation
  (SW_HIDE) — no window flash on the recurring no-op check, and child processes
  of a real re-patch inherit the hidden console too. Verified: zero visible
  windows when launched via `wscript`.

## [0.3.0] — 2026-07-04

### Added
- **Structural RTL decoration.** A new `processDirBlock` pass mirrors a block's
  actual computed left padding/border to the right side, so blockquote bars and
  list bullets land on the correct side. It is **value-agnostic** — it reads the
  real computed value rather than assuming one — because Claude styles prose with
  physical Tailwind utilities (`border-left`, `padding-left`), verified against
  the live app bundle.
- **Real-browser verification harness** (`dev/fixture/`): a static server and a
  page mimicking Claude's markup under a deliberately non-targeted class, used to
  confirm computed direction/alignment/border/padding in a real Chromium.

### Fixed
- Nested lists now indent from the right; task-list checkboxes sit on the right.

## [0.2.0] — 2026-07-04

### Fixed
- **Assistant messages now flip.** Claude Desktop no longer wraps responses in the
  old `.standard-markdown` / `.font-claude-response` classes (only the user bubble
  has a stable `data-testid`). The DOM layer is now **class-agnostic**: it applies
  `unicode-bidi: plaintext` to prose leaf tags document-wide (safe — direction is
  content-driven, so English stays LTR) and processes blocks document-wide.

### Added
- Interactive install/restore now asks for explicit confirmation ("Claude will
  close") before touching anything.
- `npm test` runs cross-platform via `node --test` auto-discovery.

### Changed
- Clearer single-window install guidance (UAC cannot elevate a window in place;
  the true single-window path is starting an elevated shell).

## [0.1.0] — 2026-07-04

### Added
- **Pure, DOM-free bidi engine** (`engine/`): script ranges, EN/AN digit and
  signed-run detection, first-strong + majority direction, LaTeX-vs-currency math
  segmentation, mirrored arrows and relations, code-vs-prose detection. Every
  input is validated (never throws) and every scan is bounded (no O(n²) path).
- **DOM runtime** (`dom/`): declarative `unicode-bidi: plaintext` core, streaming-
  settle observer, composer input guards, two-layer tables, inline island wrapping.
- **Windows patcher** (`windows/`): byte-exact injector that spares the main entry
  and preserves native modules; ASAR integrity handled by turning the Electron
  fuse **off** (encoding-agnostic); validated atomic backups with automatic
  rollback; MSIX + Squirrel auto-detect; `-Status` / `-Verify` / `-Preflight`.
- **Browser userscript** built from the same engine (`dist/claude-rtl.user.js`).

[Unreleased]: https://github.com/eliranpv11/claude-desktop-rtl/compare/v0.4.6...HEAD
[0.4.6]: https://github.com/eliranpv11/claude-desktop-rtl/compare/v0.4.5...v0.4.6
[0.4.5]: https://github.com/eliranpv11/claude-desktop-rtl/compare/v0.4.4...v0.4.5
[0.4.4]: https://github.com/eliranpv11/claude-desktop-rtl/compare/v0.4.3...v0.4.4
[0.4.3]: https://github.com/eliranpv11/claude-desktop-rtl/compare/v0.4.2...v0.4.3
[0.4.2]: https://github.com/eliranpv11/claude-desktop-rtl/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/eliranpv11/claude-desktop-rtl/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/eliranpv11/claude-desktop-rtl/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/eliranpv11/claude-desktop-rtl/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/eliranpv11/claude-desktop-rtl/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/eliranpv11/claude-desktop-rtl/releases/tag/v0.1.0
