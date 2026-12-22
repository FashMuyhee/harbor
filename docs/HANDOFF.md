# Harbor — Agent Handoff

Last updated: 2026-10-16 (Harbor gaps + decisions A–C session). Read this first, then the spec, then the Phase 1 audit.

| Doc | Path |
|---|---|
| Build spec (source of truth for scope) | `~/Downloads/harbor-spec.md` |
| Phase 1 audit (repo findings, open decisions A–J) | `~/Codes/personal/harbor/docs/phase-1-audit.md` |
| This handoff | `~/Codes/personal/harbor/docs/HANDOFF.md` |

**Harbor** is a local-first release and OTA manager for Expo apps: a SwiftUI macOS app that runs shell scripts living in each app repo (`scripts/release.sh`, `ota.sh`, `status.sh`). The scripts hold all the release logic so GitHub Actions can run them unchanged later. Builds are local (`eas build --local`), submission uses `eas submit --path`.

---

## 1. Decisions already made (don't re-ask)

From the user, answering spec §9:

| Topic | Decision |
|---|---|
| Repos | `~/Codes/work/teleops-mobile` (**pilot**), `~/Codes/work/luckygridbet-mobile` (Phase 8). Other folders in `~/Codes/work` aren't Expo apps. |
| Release base branch | **`main`** for both apps. The old flow released from `dev`; `main` has now been updated to match `dev` in both repos (see §2). |
| Update-policy host | **Firebase Remote Config** |
| Play track | **production, 100%** (no staged rollout) |
| `release/*` branches and tags | **Pushed to remote** |
| Branching model (2026-10-16) | `dev` = daily work + `preview` OTAs → **Promote dev → main** (Harbor button, confirmed) → production OTAs **from `main`** (`--current`). Store releases are cut from `main` and only **tag** `vX.Y.Z` (with the native fingerprint); **no release branch per release**. When `main` has native changes the live binary lacks, the fingerprint check blocks the OTA and the fix goes out as a **hotfix**: `--targets <v> --cherry-pick <sha>`, which creates `release/<v>` from the tag only then. The user wants few branches and everything automatic. |
| Next store release | **2.1.2, as is.** It was bumped (iOS 65, Android 61) but never built or released; live is 2.1.1 on both stores. Release with `--bump none` ("2.1.2 as is" in Harbor). |
| Min macOS for Harbor | **macOS 26**, so SwiftData is fine |
| A: eas-cli (2026-10-16) | **Pinned devDependency** `eas-cli@25.0.0` in teleops. Scripts use `$EAS_BIN`, else `node_modules/.bin/eas` (absolute path), else `eas`, else npx |
| B: login-shell PATH (2026-10-16) | **`~/.zprofile`** now runs `fnm env` and exports `ANDROID_HOME` + `JAVA_HOME` (17), so `zsh -lc` from Finder gets fnm's Node 24, the SDK and JDK 17. Harbor's own fnm prelude is now redundant but harmless |
| C: staging (2026-10-16) | **Reuse `preview`** as staging. Nothing to change: eas.json has a `preview` channel and Harbor's OTA picker offers preview / production |
| G, H, I, J | **On hold** by the user (update policy work comes later). Don't start Phase 7 until they come back to it |
| Repo layout | Work directly in the real repo folder. **Don't create sibling worktrees/copies** of an app repo; the user didn't want that. Temporary worktrees are only for `ota.sh` under the repo's gitignored `.worktrees/`, per spec 4.5. |

Facts that differ from the spec:
- Both apps are on **Expo SDK 58**, not 53.
- The Harbor app folder `~/Codes/personal/harbor` is a local git repo (no remote) with the Xcode project; see §2 Phases 5–6.

---

## 2. Done so far

### Phase 1: audit ✅
Written to `docs/phase-1-audit.md`. Read it; it has the details on the existing update code.

### Git: main brought up to date with dev (both repos) ✅ pushed
- **teleops-mobile:** `main` fast-forwarded `0899064 → a865e08` (== `dev`). Remote: `github.com/jmosesx86/teleops-mobile`.
- **luckygridbet-mobile:** `dev` merged into `main` with a regular merge commit `235eced5`, matching how that repo has always updated main (a long run of `Merge branch 'dev'` commits). There was no force-push. Its `main` has an older second root history, so a fast-forward was impossible; the only content on main that isn't on dev is `README.md`. Remote: `gitlab.com/luckygrid/luckygridbet-mobile`.

### Phase 2 on teleops-mobile ✅ committed locally, NOT pushed
Working copy: `~/Codes/work/teleops-mobile`, checked out on **`chore/harbor-release-config`**:

```
f4fcc2d chore(release): move versioning to app.version.json and add status.sh   ← Harbor Phase 2
c2b6bfc chore(deps): move to Expo SDK 58 stable and align dependencies          ← user's SDK work (branch chore/expo-sdk-58-stable)
a865e08 fix(profile): ...                                                        ← main / dev
```

Neither `chore/expo-sdk-58-stable` nor `chore/harbor-release-config` is pushed, and `main` is still at `a865e08`. **The user hasn't yet approved pushing or fast-forwarding main.** Ask before doing it.

What `f4fcc2d` changed:
- **`app.version.json`** (new) is the single version source: `{"version":"2.1.2","iosBuildNumber":"65","androidVersionCode":61}`. Scripts edit it with `jq`.
- **`version.config.js` / `.d.ts`** now only read `app.version.json` and export `VERSION`, `IOS_BUILD_NUMBER`, `ANDROID_VERSION_CODE`. `RUNTIME_VERSION` was removed.
- **`app.config.ts`**:
  - `runtimeVersion: RUNTIME_OVERRIDE ?? { policy: 'appVersion' }`
  - `extra.otaCritical = OTA_CRITICAL === 'true'`
  - `extra.otaLabel` is **only added when `OTA_LABEL` is set**. ⚠️ Expo's config serializer turns `null` into `{}`, so `?? null` (as in the spec) would ship a truthy `{}` label. App code must read `extra.otaLabel ?? null`.
- **`eas.json`**:
  - `cli.appVersionSource: "local"`; `autoIncrement` removed from production.
  - Submit fields use env interpolation. eas-cli expands `$VAR` only in `serviceAccountKeyPath`, `ascApiKeyPath`, `ascApiKeyId`, `ascApiKeyIssuerId`. The variables are:
    - iOS: `$EXPO_ASC_API_KEY_PATH`, `$EXPO_ASC_KEY_ID`, `$EXPO_ASC_ISSUER_ID`, plus the existing `ascAppId: 6740001569`
    - Android: `$GOOGLE_SERVICE_ACCOUNT_KEY_PATH`, `track: production`
  - So `npm run submit:*` now needs these env vars. The Play key exists locally at `./tele-ops-app-service-account.json` (gitignored). There's **no ASC `.p8` key on disk yet**.
- **`.gitignore`** gained `/build/`, `/.worktrees/`, `/.secrets/`.
- **`scripts/status.sh`** (new, read-only):
  - Usage: `scripts/status.sh [--limit N] [--no-eas] [--pretty]`.
  - Outputs a single JSON document (`schema: 1`) with `local`, `git` (branch, head, dirty, `v*` tags, merged local/remote `release/*` branches), and `eas.builds` + `eas.updates` (grouped channel → runtime → updates).
  - EAS failures become `{"error": "..."}` instead of failing the script.
  - It runs EAS calls in parallel. `update:list --json` has no timestamps (the age is only in the message text, e.g. `(6 days ago by x)`), so it parses `age`/`actor` and calls `update:view` only for the newest group per channel to get the exact `createdAt`. It also parses `label` from messages shaped `<x.y.z+ota.N> — <msg>`.
  - About 12 s with EAS, under 1 s with `--no-eas`.
  - Written for **bash 3.2** (macOS `/bin/bash`): no `mapfile` or associative arrays, and `${ARR[@]+"${ARR[@]}"}` for possibly empty arrays.
  - EAS binary: `$EAS_BIN`, else `eas`, else `npx --yes eas-cli`.

Verified: `status.sh` JSON is valid, including the error path (`EAS_BIN=false`); `npx expo config` resolves version/build numbers/runtime policy and the OTA env vars; `tsc` shows no errors in the changed files.

**Live Play (read by Harbor 2026-10-16):** production + beta = 2.1.1 (58).

**Build numbers:** before switching to local versioning, EAS remote counters were iOS **64** / Android **60** and local is **65 / 61**, so local is ahead and nothing is lost. The latest EAS *cloud* production builds are 2.1.0 (iOS 62 / Android 57); 2.1.1 and 2.1.2 were built some other way. **Which build is actually live in each store is unconfirmed.**

### Phase 3 on teleops-mobile 🟡 written + dry-run tested, committed locally, NOT pushed
`aec1685 chore(release): add scripts/release.sh` on top of `f4fcc2d` (same branch `chore/harbor-release-config`).
- `scripts/release.sh [--bump p|m|M | --version X.Y.Z] [--platform] [--track production|internal] [--branch] [--no-submit] [--no-push] [--dry-run] [--yes]`.
- `--no-push` (not in spec) keeps commit/tag/branch local, for testing without touching `origin/main`.
- `--track internal` → submit profile **`internal`** added to `eas.json` (`extends: production`, android `track: internal`). `eas submit` has no `--track` flag; eas-json merges extends per platform (`{...base, ...update}`), so iOS inherits unchanged and lands in TestFlight either way.
- Preflight collects every problem before stopping; in `--dry-run` it prints them and the full plan, then exits 1 with `ok:false`. Also guards the new build number against the last EAS cloud build (iOS 62 / Android 57 today), and requires `--yes` when stdin isn't a TTY (Harbor must pass it after its own confirmation).
- `RESULT_JSON` is printed by an EXIT trap, so it appears on failure too: `{ok, error ("failed during <stage>"), dryRun, previousVersion, version, iosBuildNumber, androidVersionCode, platforms, track, branch, commit, pushed, tag, releaseBranch, artifacts{ios,android}, submit{ios,android: submitted|failed|skipped|declined|dry-run}, preflightProblems[], durationSec}`. Argument errors (exit 2) happen before the trap and print no RESULT_JSON.
- `.easignore` now excludes `/.worktrees/`, `/.secrets/`, `*.p8`, `*.aab/ipa/apk`, the Play key JSON. (EAS uses `.easignore` *instead of* `.gitignore`; Firebase plist/json are deliberately still shipped.)
- Builds run all platforms first, then one confirmation, then submits. A failed build exits with the rebuild command; the tag stays.
- **Not yet done:** real run. Needs the user's go-ahead because even `--no-submit` pushes to `main` unless `--no-push`. Suggested: `scripts/release.sh --platform android --no-submit --no-push` from a clean `main` that includes these commits; then `--track internal`. iOS submit still blocked on an ASC `.p8` key.

- `c7f0629 fix(release)`: TERM/INT now map to exit 143/130, so a cancelled run reports `ok:false` (found via Harbor's Cancel).

### Phase 4 on teleops-mobile 🟡 written + dry-run/harness tested, committed locally, NOT pushed
`a269766 chore(release): add scripts/ota.sh` (branch `chore/harbor-release-config`).
- `--targets a,b` publishes from `release/<v>`; it never falls back to main. It uses whichever of local/origin is ahead (diverged = error), fast-forwards, cherry-picks with `-x` (abort on conflict), and pushes `release/<v>` if anything is unpushed.
- `--current` / `--force-runtime` publish `origin/<--branch, default main>` from a detached `.worktrees/current`.
- `eas update --branch <channel> --environment <channel>` (SDK 55+ requires `--environment`; override with `$OTA_EAS_ENVIRONMENT`). Channels map 1:1 to branches (production, preview, development).
- Worktrees have no `.env*`, so `EXPO_PUBLIC_*` come from the EAS environment, like the store builds. The main checkout's `.env.local` would otherwise be inlined. Firebase plist/json are copied in.
- Label = `<runtime>+ota.<max(groups on channel+runtime, highest existing N)+1>`, paged through `update:list`.
- **Legacy commits** (before `app.version.json`, e.g. today's `origin/main` a865e08 and the 2.1.2 bump `9cf1156`): version and runtime are read from `version.config.js` (`RUNTIME_VERSION`). `--critical` and `--force-runtime` are refused there, because the old `app.config.ts` ignores `OTA_CRITICAL`/`RUNTIME_OVERRIDE`. The label goes in the message only.
- `npm ci` (or yarn/pnpm) runs only when the lockfile or `patches/` changed (stamp in `node_modules/.harbor-lockfile-sha`).
- Tested: all usage errors; missing branch; legacy vs modern release branch (temporary local branches, deleted afterwards); cherry-pick plan; force-runtime confirm via env; label `2.1.0+ota.3` on production. A real `--current --yes` run used an `EAS_BIN` wrapper that faked only `update`: worktree + `npm ci` + publish + RESULT_JSON all worked, and the rerun hit the dependency cache.
- **Not done:** a real publish and the spec §7 device tests on `preview` (needs a preview build on devices). Bootstrapping `release/2.1.2` (decision E) is still open: Play production is on **2.1.1**, so the release branch that matters first may be `release/2.1.1`.

### OTA safety + Claude (teleops `0c35626`, Harbor next commit) 🟡 built, gate tested, Claude untested until the CLI is signed in
- **Native fingerprint gate.** `release.sh` writes `fingerprint: <hash>` into the annotated `vX.Y.Z` tag. The hash is computed from a **clean worktree** at HEAD reusing `node_modules`, because the working copy's generated `ios/`/`android/` and `.env.local` change it (EAS never sees them). `ota.sh` fingerprints its worktree and compares it with tag `v<runtime>`. On a missing or stale hash it recomputes at the tag in `.worktrees/fingerprint-<v>` (npm ci, cached per commit in `.worktrees/fingerprint-cache/`). A mismatch → `status: blocked`, `fingerprint: mismatch`, with an `@expo/fingerprint` diff in the log. No tag → preflight problem unless `--skip-fingerprint`. Facts: `OTA_LABEL`/`OTA_CRITICAL`/`RUNTIME_OVERRIDE` **change** the hash (so they're unset); version/build numbers **don't**.
- Tested with temporary tags (all removed): no tag → blocked at preflight; tag at the same commit → match from the tag (~40 s first time) → published (fake EAS); tag at 0899064 (before the `teleops-store-update` native module) → blocked, with the diff listing the module dirs and autolinking.
- **`scripts/ota-context.sh`** (read-only, accepts ota.sh's args) → JSON: per target `since` (last OTA's `gitCommitHash` via `eas update:view` — that command has no `--non-interactive`; else the build tag; else the last 20 commits), commits, files with `native` flags, `nativeRiskFiles`, diff (lockfiles/binaries excluded, 60 KB cap), and `draftMessage` (commit subjects, `chore(release)` skipped). `scripts/lib/harbor-common.sh` holds the shared helpers.
- **Harbor OTA tab:** "Draft from Commits" and "Ask Claude". Ask Claude runs **Claude Code headless with the user's Claude subscription (no API key)**: `claude -p … --output-format json --json-schema <ClaudeReview> --tools '' --no-session-persistence [--model]`, with the prompt from a 0600 temp file on stdin, cwd = repo (picks up CLAUDE.md). It's cancellable. The result is a review card (risk, summary, native concerns, test focus) with **Apply Suggestions** (message, critical, rollout). The "Escape hatches" disclosure adds "Skip the native fingerprint check". Settings → Claude: status check, model picker (account default / `claude-opus-5-5` / `claude-sonnet-5-5`), and setup steps. The CLI is looked up on the login-shell PATH, then `~/.local/bin/claude`, then `~/.claude/local/claude`.
- **Verified end to end (2026-10-16):** the CLI is installed via npm under fnm (`claude` 2.1.301), signed in, and its account default model is `claude-opus-5-5`. A shell review of force-publishing main → 2.1.0 (74 KB prompt) came back in ~25 s with `structured_output` holding all 10 schema keys. In Harbor (release/2.1.0 + force runtime, using a temporary local branch since deleted), the context loaded, the review rendered, and it flagged the `teleops-store-update` native module plus subtler risks (`StoreUpdateHost` at the root, SecureStore's sync API, the SQLCipher probe). "Apply Suggestions" wasn't clicked in the UI test.
- **Live store state (2026-10-16, via Harbor with the user's ASC key):** App Store **2.1.1 Ready for sale**, TestFlight 2.1.1 (64) Valid; Play production 2.1.1 (58). → Bootstrap tag **`v2.1.1`** at the commit those builds came from (2.1.1 bump `d1f4d65` is the likely candidate; confirm), plus `release/2.1.1`.

### Branching model: promote, tag-only releases, lazy hotfix branches (2026-10-16) ✅ pushed
- `release.sh`: `--bump none` releases app.version.json as is (no bump commit; tags HEAD). No `release/X.Y.Z` branch anymore; pushes `HEAD:main` + the tag atomically. Refuses a version that's not above the newest `v*` tag. Dry-run on the real repo: "releasing 2.1.2 as is (iOS 65, Android 61; no bump)", fingerprint `9a80008e010d`.
- `lib/harbor-common.sh`: `resolve_release_ref` falls back to tag `v<v>` (`RR_FROM_TAG=1`); `NATIVE_RE` moved here.
- `ota.sh`: `--targets` from a tag publishes the tag detached (nothing pushed); with `--cherry-pick` it creates `release/<v>` from the tag, cherry-picks, pushes (branch deleted again on conflict). `--current` on a never-released version says so; a fingerprint mismatch on `--current` prints the hotfix command.
- New `scripts/promote.sh [--from dev] [--to main] [--dry-run] [--yes]`: promotes **origin/dev** (local unpushed commits are not included): fast-forward push of the exact commit, else a `--no-ff` merge in `.worktrees/promote` (the user's checkout is never touched); conflict → abort, list files, push nothing. Reports commits, native files in the promotion, and native files since the last release tag (→ "OTAs from main will be blocked").
- Tested in a scratch repo with a bare origin + fake EAS: fast-forward, merge, conflict, no-TTY refusal, tag-only publish, first hotfix creating+pushing `release/2.1.2`, reuse of the existing branch, never-released errors. Real-repo `promote.sh --dry-run`: nothing to promote (`dev` = `main` = `a865e08`).
- Harbor: header button **Promote dev → main** (sheet: dry run → commits, ff/merge, native warning → confirm → job). Release tab: "**2.1.2 as is**" segment, default when the local version has no tag and is above every release. OTA tab: **Source = Main | Hotfix a release**; hotfix lists released versions (tags ∪ release branches) and a checkbox picker of `origin/main` commits since `v<version>` (native-touching ones flagged); a blocked Main preview shows "Hotfix <v> Instead". Status "Releases" card is tag-based. Verified visually in the running app (Promote sheet, Release default, OTA source switch).

### Phases 5–6: Harbor macOS app 🟡 built, running, partly verified (git repo initialised here, committed locally)
`~/Codes/personal/harbor` is now a git repo (no remote). The Xcode project is hand-written (`objectVersion 77`, **synchronized folder group**), so any file under `Harbor/` is compiled automatically and there's no need to edit the pbxproj. Build: `xcodebuild -project Harbor.xcodeproj -scheme Harbor -derivedDataPath build/DerivedData build`. Ad-hoc signed, no sandbox, no hardened runtime, Swift 6 + approachable concurrency, macOS 26.

Layout:
- `Services/ScriptProcess.swift`: `posix_spawn` of `/bin/zsh -lc "<prelude>\ncd <repo> && <cmd>"` in a **new process group**. Cancel = SIGTERM to `-pid`, SIGKILL after 10 s. Line streaming via reader threads; `\r` splits progress lines.
- `Services/Secrets.swift`: Keychain (service `com.fashmuyhee.Harbor`, **per-project** accounts `project.<uuid>.{ascKeyID,ascIssuerID,ascPrivateKey,playServiceAccount}`, global `global.expoToken`). `JobEnvironment` passes a **whitelisted** env (HOME/USER/LANG/TMPDIR…, PATH=/usr/bin:/bin…) so Finder and Xcode launches behave the same. It writes 0600 key files in a 0700 temp dir, deleted at job end, and builds a `Redactor`.
- `Services/JobQueue.swift`: FIFO. `build` is exclusive; `ota` waits for no build and no other OTA for the same project; `preview` (dry-run) starts immediately. Whatever waits blocks the jobs behind it. Logs go to `~/Library/Application Support/Harbor/Logs/*.log` (0600). The job list itself is in memory only.
- `Services/JWT.swift` + `StoreClients.swift`: ASC ES256 (CryptoKit), Play RS256 (`SecKeyCreateSignature`, after unwrapping PKCS#8 → PKCS#1 with a tiny DER reader). Play: `edits.insert → tracks.list → edits.delete`.
- `Services/DataServices.swift`: `StatusService` (status.sh), `StoreService`, `ProjectDetector` (`npx --no-install expo config --json --type public` + `eas.json` ascAppId). Data is cached as JSON on the SwiftData `Project` and auto-refreshed every 5 min, skipping projects with an active job.
- Views: Overview cards, Status/Release/OTA/Settings tabs, Jobs (log, Cancel, Copy, Show log file), Settings (EXPO_TOKEN, **shell prelude**, "Check Login Shell").
- Release/OTA flow: Preview (`--dry-run`) must succeed with the *same* args before Run is enabled; Run asks for confirmation, then passes `--yes`. Play track defaults to **internal** in the UI.
- **Phase 4 interface Harbor already assumes:** `ota.sh --targets a,b | --current --platform --channel --message [--critical] [--rollout N] [--cherry-pick a,b] [--force-runtime] [--dry-run] [--yes]`. For `--force-runtime` without a TTY, the typed confirmation arrives in env **`OTA_FORCE_RUNTIME_CONFIRM`** (must equal the comma-joined targets). It must print `RESULT_JSON:` and exit 0 only on success.

Verified by driving the app (launched with `open`, i.e. Finder-like env):
- Add Project detection (teleOps, bundle/package `teleOps.siatech.com`, ASC app ID).
- Status tab from a real status.sh run; persistence across relaunch.
- Play key import into the Keychain → **live Play data: production 58 (2.1.1), beta 2.1.1 (58)**. This answers "what's live on Play": 2.1.1, not 2.1.2.
- Release preview with parsed problems, Run kept disabled.
- Log has no secrets and is 0600; temp key dir removed.
- Cancel kills the whole tree, with no orphans.

Found and fixed: the Finder-launch PATH has no `npx`/`eas`, because fnm only lives in `~/.zshrc` and there's no `~/.zprofile`. Harbor's default shell prelude is `command -v fnm … && eval "$(fnm env --shell zsh)"`, which is editable in Settings. Decision B (moving it into `~/.zprofile`) is still the user's call.

**UI pass (2026-10-16):** `Views/Components.swift` holds the shared pieces: `ProjectIconView`, a squircle that loads the repo's icon via `Project.iconPath` (detected from `expo config`, `ios.icon ?? icon`, backfilled at launch for older projects) with a monogram fallback; `Card`, `VersionTile`, `StatusDot`, `PlatformBadges`, `InfoRow`; and `StoreSnapshot.iosTile/playTile`. "Add …/Set …" errors count as *not connected* (grey), not as failures. Overview has a hero header and cards with Local / App Store / Play tiles. The project detail has a header (64 pt icon) and a card-based Status tab. Harbor's own icon is generated by `swift tools/make-app-icon.swift Harbor/Assets.xcassets/AppIcon.appiconset`; the accent colour is in `AccentColor`.

**Gaps closed (2026-10-16):**
- **Job history persists**: `~/Library/Application Support/Harbor/jobs.json` (0600, last 200 finished jobs; saved on every scheduler pass). Logs aren't copied into it: a restored job reads its log file back when selected (last 20,000 lines). A job that was queued/running when Harbor quit comes back as cancelled/failed with that reason. Jobs list: right-click → Remove from History, Delete key, Clear Finished.
- **Quit guard**: quitting with active jobs asks first, then cancels them (SIGTERM to each process group) and waits up to 12 s. *Not clicked through in the UI yet.*
- **Queue rules tested** with real processes: `tools/job-queue-test/run.sh` compiles Harbor's sources (minus `HarborApp.swift`) with a test main and checks 21 cases: build exclusivity, previews alongside builds, same-project OTAs serial, FIFO waiting, cancel queued/running, failure, history reload, interrupted jobs, Clear Finished, file mode. All pass. Real `eas build` jobs still haven't gone through it.
- **OTA tab**: Reset (whole form, changes, review, preview), Clear in Changes (loaded changes + review), and on the review card **Ask Again** (re-reads changes, new review) and Dismiss. Preview sections have Clear. Release tab has Reset too. Disabled Publish OTA / Run Release are dimmed (prominent buttons kept their tint).
- **Apply Suggestions verified** in the app: a live review of main → preview (high risk: no 2.1.2 tag, so no diff) filled the message, left critical off and set rollout 10%. The resulting dry run failed as designed: "2.1.2 hasn't been released (no tag v2.1.2)".
- Removing a project, a store key or the Expo token now asks in an alert.
- New app icon: the "Ascend" mark (a rising chevron over a launch pad) on a frosted-glass teal squircle; accent colour is teal (#0D9488 light, #2DD4BF dark) (`tools/make-app-icon.swift`; `--preview <png>` renders one 1024 px image).

**Still not verified:** a real release run, a real OTA publish, the quit guard dialog.

---

## 3. Current state of the machine

| Item | State |
|---|---|
| Xcode 27.0, CocoaPods, fastlane, JDK 17, jq | ✅ |
| `eas-cli` | Pinned devDependency 25.0.0 in teleops (`node_modules/.bin/eas`); not installed globally. Logged in as `fashmuyhee` (also Admin on `soft-structures`, which owns both apps) |
| Android SDK | at `~/Library/Android/sdk`; `ANDROID_HOME` set in `~/.zprofile` |
| Node in login shell | `~/.zprofile` runs `fnm env`, so `zsh -lc` (even with a bare PATH) gets fnm's Node 24.21.0, like the terminal |
| teleops git | **Pushed 2026-10-16 (user-approved):** `main` = `dev` = `origin/*` at `d666a2e`; `chore/expo-sdk-58-stable` and `chore/harbor-release-config` on origin; tag **`v2.1.1` at `d1f4d65`** (annotated, no fingerprint line: legacy commit, ota.sh computes it from the tag). The 2.1.1 builds were local (not in EAS); TestFlight 2.1.1 (64) was uploaded Oct 14, before the native store-update commit `3bd6367` (Oct 16), so `d1f4d65` matches its native code. Later (user-approved): `7d020cd chore(release): pin eas-cli 25.0.0` pushed and `main` fast-forwarded to it, and `dev` fast-forwarded to the same commit (`main` = `dev` = `origin/*` = `7d020cd`). Local checkout is on `chore/harbor-release-config`. release.sh needs `main` checked out. No `release/*` branches. |
| luckygrid working copy | on `sdk-update`, with uncommitted `package.json`/`package-lock.json` changes (not ours) and an untracked, not-gitignored `lucky-grid-production.aab` at the root. Don't touch it. |

---

## 4. Open decisions (A–C decided, see §1; G–J on hold until the user returns to the update policy)

| # | Question | Recommendation |
|---|---|---|
| G | Policy storage | One dedicated Firebase project for both apps; the apps read Remote Config via the **REST fetch** endpoint from JS (no native dep, no rebuild); Harbor writes it with a service-account RS256 JWT (the same signer it needs for Play) |
| H | Critical OTA: boolean `otaCritical` (spec) vs counter | Adopt luckygrid's **`otaCriticalIndex` counter** for both apps (a device that skipped a critical update still treats later ones as critical). Phase 2 shipped the boolean per spec; switching is a small change |
| I | teleops' existing `UpdateGate` blocks on **every** OTA; the spec wants blocking only for critical | Confirm this behaviour change |
| J | teleops has no analytics SDK for the OTA label | Skip analytics for teleops or pick an SDK; luckygrid has Sentry |

---

## 5. What's next

### Phase 3: `scripts/release.sh` in teleops-mobile (written; see §2; real-run testing pending)
Spec §4.4. Notes specific to this repo:
- **Preflight:**
  - Clean tree, on `main` (allow override via `--branch` / `RELEASE_BRANCH`), up to date with `origin/main`.
  - Tools: Xcode, `pod`, `fastlane`, Android SDK (`ANDROID_HOME` or `~/Library/Android/sdk`), JDK 17, eas-cli + `eas whoami`.
  - Submit env vars present (unless `--no-submit`). Default `GOOGLE_SERVICE_ACCOUNT_KEY_PATH` to `./tele-ops-app-service-account.json` if it's unset and the file exists.
- **Bump:** `jq` on `app.version.json`. `iosBuildNumber` +1 (string), `androidVersionCode` +1 (int), never decrease. Consider guarding against the EAS remote counter / ASC max build too.
- **Git:**
  - Commit `chore(release): vX.Y.Z`, tag `vX.Y.Z`, push both (no release branch; see the branching model in §1).
  - On build failure after the commit, leave the tag and print what happened. No rollback.
- **Build:**
  - `eas build --local --profile production --platform <p> --output build/<p>-X.Y.Z.<ipa|aab> --non-interactive`.
  - Firebase files `google-services.json` / `GoogleService-Info.plist` are gitignored but present locally; `app.config.ts` only registers Firebase when both exist.
  - The production profile uses the `production` EAS environment (env vars like `APPLE_TEAM_ID`, `EXPO_PUBLIC_*`).
- **Submit:** `eas submit --platform <p> --profile production --path <artifact> --non-interactive`. Confirm first unless `--yes`.
- **Output:** a final line `RESULT_JSON:{version, iosBuildNumber, androidVersionCode, artifacts, submit, durationSec}`.
- **`--dry-run`:** prints every command and changes nothing.
- Match `status.sh` style: bash 3.2-safe, `set -euo pipefail`, logs to stderr, `EAS_BIN` resolution.
- **Testing (spec §7):** dry-run first, then a real run with `--no-submit`. Only then submit, to **TestFlight / Play internal**. Note that `eas.json` track is `production`, so pass `--track internal` for testing. Never test on production users.

### Then
- **Phase 4:** `scripts/ota.sh` (spec 4.5). Worktrees in `.worktrees/release-<v>`; label `<v>+ota.<n>` where n = count from `eas update:list --branch <channel> --runtime-version <v> --json` + 1; `--force-runtime` sets `RUNTIME_OVERRIDE` and requires typing the version. Test on the `preview` channel (decision C).
- **Phase 5–6:** the Harbor macOS app in `~/Codes/personal/harbor` (Xcode project `Harbor`, target `Harbor`, macOS 26, SwiftData):
  - Registry, status (parse `status.sh` JSON), ASC API (ES256 via CryptoKit), Play API (RS256 via `SecKeyCreateSignature`; `edits.insert` → `tracks.list` → `edits.delete`).
  - Job queue: one native build at a time; OTAs only while no build is running; SIGTERM the process group on cancel.
  - Keychain secrets passed as env vars, with temp key files `0600`, redacted in logs.
  - Run scripts via `/bin/zsh -lc` (see decision B).
- **Phase 7:** update policy plus app-side changes. **Extend** teleops' existing `src/features/updates/` (`store-update-check.ts`, `UpdateGate`, `useAppBoot` 2.5 s → 4 s, snooze 24 h → 3 days). Don't replace it. Guardrail: never raise `minSupported` above a version live in that store.
- **Phase 8:** luckygrid.
  - Its version is a literal `"0.1.0"` in `app.config.ts` and it already uses `runtimeVersion: appVersion` + `otaCriticalIndex`.
  - Its store-update check exists only on the unmerged `feat/store-update` branch.
  - It has no Firebase and no iOS submit config.

---

## 6. Ground rules the user expects
- Ask before pushing, force-anything, or changing a remote `main`. Fast-forwards and normal merges are preferred, never history rewrites on shared branches.
- Don't touch uncommitted work in the user's checkouts.
- Don't commit secrets: `*.p8` and the service-account JSONs are gitignored; keep it that way.
- Commit message trailer: `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
