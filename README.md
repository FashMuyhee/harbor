# Harbor

Harbor is a native macOS app for shipping Expo (React Native) apps. You run
the whole release from one window: store builds, store uploads, App Store and
Google Play promotion, and over-the-air (OTA) updates. Everything runs on your
own Mac.

All release logic lives in shell scripts inside each app repo
(`scripts/status.sh`, `release.sh`, `ota.sh`, `promote.sh`), so CI can run the
same scripts later without changes. Harbor runs those scripts, keeps your
store keys in the Keychain, talks to the App Store Connect and Google Play
APIs directly, and shows what is live where.

## What it can do

**See what's live**
- Overview of every app: the local version and build numbers next to what is
  live on the App Store, TestFlight and each Google Play track.
- Status tab per app: git state, release tags, recent EAS builds, OTA updates
  per channel (Preview / Production), local build artifacts and recent jobs.
- Data refreshes on its own every 5 minutes. Apps with a build or OTA running
  are skipped, so the refresh never races a script.

**Ship store releases**
- Release a new version: bump patch, minor or major, set an exact version, or
  release the current version as it is. Pick iOS, Android or both.
- Builds are local (`eas build --local`). The release is tagged `vX.Y.Z`
  along with its native fingerprint.
- Uploads go straight to the stores from Harbor (no `eas submit`): the App
  Store Connect build-upload API for `.ipa`, and the Play Edits API for `.aab`
  (streamed from disk, then validated and committed).
- Uploads survive a bad connection: the log shows progress and speed every
  30 seconds, a piece that drops or slows below 32 KB/s for 2 minutes is sent
  again on its own (up to 5 tries), and Play uploads resume from what Google
  already has instead of starting over.
- **Check** validates the upload against each store without changing
  anything. Each store passes Check on its own, so a Play problem doesn't
  block the App Store, or the other way round.
- **Promote to production**: submit the App Store build for review and promote
  a Play build between tracks.
- **Upload an existing build** again after a failed upload, without
  rebuilding.

**Ship OTA updates**
- Publish to `preview` or `production` from `main`, or **hotfix** an older
  release by cherry-picking chosen commits onto it.
- **Native fingerprint gate**: if the code has native changes that the live
  binary doesn't have, the OTA is blocked and Harbor offers a hotfix instead.
- Labels like `2.1.2+ota.3`, critical flag, staged rollout percentage.
- **Draft from Commits** writes the update message from git history.
- **Ask Claude** (optional) reviews the changes with your local Claude Code
  CLI: risk, native concerns and what to test. **Apply Suggestions** fills in
  the form.

**Git flow**
- **Promote dev → main** with one button: a fast-forward when possible,
  otherwise a merge in a temporary worktree. Your checkout is never touched.

**Jobs**
- A job queue that keeps things safe: one native build at a time, OTAs wait
  for builds, previews (dry runs) start right away.
- Live logs with secrets redacted. Logs are saved to
  `~/Library/Application Support/Harbor/Logs` (mode 0600). Cancel stops the
  whole process tree.
- Job history survives relaunches. Quitting with jobs running asks first.

**Safe by default**
- Every Release and OTA needs a successful **Preview** (`--dry-run`) with the
  same options before **Run** is enabled. Then you confirm once more.
- Store keys (ASC `.p8`, Play service account JSON) and the Expo token live in
  the macOS Keychain. They're written to temporary 0600 files only while a job
  runs, and deleted when it ends.

## Requirements

| Need | For |
|---|---|
| macOS 26 or later (Apple silicon or Intel) | Harbor itself |
| An Expo app repo with Harbor's scripts in `scripts/` | Everything (see below) |
| Node (via fnm, nvm or similar) and `eas-cli`, ideally as a devDependency | Builds and OTAs |
| Xcode, CocoaPods, fastlane | iOS builds |
| Android SDK and JDK 17 | Android builds |
| `jq`, `git` | The scripts |
| App Store Connect API key (`.p8`, key ID, issuer ID) | App Store data and uploads |
| Google Play service account JSON | Play data and uploads |
| Claude Code CLI, signed in (optional) | Ask Claude |

Harbor runs scripts through a login shell (`zsh -l`), so whatever
`~/.zprofile` sets up (Node, `ANDROID_HOME`, `JAVA_HOME`) is what the scripts
get, even when Harbor is opened from Finder. If your version manager is only
set up in `~/.zshrc`, add it to the **Shell prelude** in Settings (⌘,), then use
**Check Login Shell** to confirm.

### Release scripts in the app repo

Harbor drives each app through scripts that live in its repo, so CI can run
them too:

| Script | What Harbor uses it for |
|---|---|
| `scripts/status.sh` | Read-only JSON: version, git, EAS builds and updates |
| `scripts/release.sh` | Bump, tag, local build (`--dry-run`, `--yes`, `--no-submit`) |
| `scripts/ota.sh` | Publish an OTA (`--current` or `--targets`, `--cherry-pick`) |
| `scripts/ota-context.sh` | Commits and diff since the last OTA, for drafts and Ask Claude |
| `scripts/native-check.sh` | Exactly whether code needs a store build or can be an OTA (Expo fingerprint), and which commits made it native |
| `scripts/promote.sh` | Promote the dev branch to the base branch |

You don't copy them. When you add an app that uses EAS Update (`expo-updates`),
Harbor writes whichever are missing, plus `scripts/lib/harbor-common.sh`,
`scripts/harbor.env` (branches, OTA channels, build profile and gitignored
Firebase files, read from the repo's git, `eas.json` and app config) and
`app.version.json` (seeded from `expo config`). It also adds `/build/` and
`/.worktrees/` to `.gitignore`, and commits nothing. An app's **Settings** tab
can add missing scripts later or replace them with the version bundled in
Harbor.

Harbor can't safely edit `app.config.ts` or `eas.json` for you; the Add App
sheet lists what still needs changing.
[docs/repo-scripts.md](docs/repo-scripts.md) has the details. Each script prints
a final `RESULT_JSON:{...}` line (`status.sh`, `ota-context.sh` and `native-check.sh` print plain
JSON) and exits 0 only on success.

## Install

1. Download `Harbor-<version>.zip` from the
   [latest release](https://github.com/FashMuyhee/harbor/releases/latest).
2. Unzip it and drag **Harbor.app** to **Applications**.
3. Harbor is signed with its own certificate, not notarized, so macOS blocks
   the first launch.
   Clear the download quarantine once:

   ```bash
   xattr -dr com.apple.quarantine /Applications/Harbor.app
   ```

   Or open it once, then go to **System Settings → Privacy & Security** and
   click **Open Anyway**.
4. Open Harbor. Your keys are stored in the Keychain. If an earlier, ad-hoc signed
   build saved them, macOS asks once per key: click **Always Allow**. Harbor then
   re-saves the key so it isn't asked again, updates included.

### Build from source

```bash
git clone https://github.com/FashMuyhee/harbor.git
```

Releases are signed with a self-signed **Harbor Code Signing** certificate,
which you won't have. Build ad-hoc signed instead (the Keychain then asks again
after each rebuild):

```bash
cd harbor && xcodebuild -project Harbor.xcodeproj -scheme Harbor -configuration Release -derivedDataPath build/DerivedData-release CODE_SIGN_IDENTITY=- build
```

```bash
ditto build/DerivedData-release/Build/Products/Release/Harbor.app /Applications/Harbor.app
```

## Using Harbor

### 1. Set up once

Open **Settings** (⌘,):

1. **Expo**: paste an `EXPO_TOKEN` (or rely on `eas login` on this
   Mac).
2. **Shell prelude**: leave the default prelude, or add what your shell
   needs. Click **Check Login Shell**: it lists where it found `node`,
   `npx`, `eas`, `jq`, `git`, `pod`, `fastlane`, `java` and `ANDROID_HOME`,
   and marks anything missing.
3. **Claude** (optional): check the CLI status and pick a model.

### 2. Add an app

Click **Add App** and choose the Expo repo folder. Harbor reads the app name,
icon, bundle ID / package name and App Store app ID from `expo config` and
`eas.json`. If the app uses EAS Update and the release scripts are missing,
Harbor writes them into the repo (see
[Release scripts in the app repo](#release-scripts-in-the-app-repo)); review and
commit them. Then open the app's **Settings** tab and add:
- the App Store Connect key (key ID, issuer ID, `.p8` file)
- the Google Play service account JSON

The Overview cards now show live store versions next to your local version.

### 3. Release to the stores

1. Open the app → **Release**.
2. Choose the version (bump, exact, or "as is"), the platforms and the Play
   track. **Internal** is the default; use it for testing.
3. Click **Preview**. The dry run lists every problem it finds (dirty tree,
   missing tools, version not above the last tag…) and the full plan.
4. When Preview passes, click **Run Release…** and confirm. Harbor tags the
   release, builds locally, then queues the store upload as a follow-on job.
5. Follow it in **Jobs**. When the upload is done, use **Check**, then
   **Promote to production** to send the iOS build for review or move the
   Play build to production.

### 4. Ship an OTA update

1. Open the app → **OTA**.
2. **Source**: **Main** for the current release, or **Hotfix a release** to
   pick an older version and the commits to cherry-pick onto it.
3. Pick the channel (`preview` first), platforms, and optionally critical and
   rollout %.
4. **Draft from Commits** or **Ask Claude** for the message and a risk review.
5. **Preview**. If the native fingerprint doesn't match the live build, the
   OTA is blocked; use **Hotfix … Instead** or ship a store release.
6. **Publish OTA…** and confirm.

### 5. Promote dev → main

The **Promote dev → main** button in the app header checks whether `dev` has
commits `main` doesn't. If it doesn't, there's nothing to promote. If it does,
it lists them and says whether `main` fast-forwards or gets a merge commit
(a conflict is caught here, before you confirm). Confirm to push. Your local
`dev` is used, unpushed commits included. Native changes don't stop a
promotion: they're checked when you publish an OTA from `main`.

## Battery and resource use

Measured on the Release build (v0.1.0), with the window open and idle:

| | Idle | During a background refresh |
|---|---|---|
| CPU | ~0.0% | up to ~8% for a few seconds, once a minute at most |
| Memory | ~43 MB | ~45–64 MB |
| Energy impact (Activity Monitor) | 0.0 | short spikes |
| Threads | 3–5 | 8–13 |

Why it stays light:
- No polling loops: script output is read with blocking reads on background
  threads and handed to the UI in 100 ms batches, so a noisy Gradle build
  doesn't flood the main thread.
- Only running jobs tick their timers. Finished rows in the history don't
  redraw.
- Each job keeps the last 20,000 log lines in memory. The full log is on disk
  and is what **Copy** uses.
- The background refresh checks once a minute and only does work for data
  older than 5 minutes.
- Builds themselves (Xcode, Gradle) are heavy by nature. That cost belongs to
  `eas build --local`, not Harbor.

## Where things are kept

| What | Where |
|---|---|
| Apps and cached status | SwiftData's default store, `~/Library/Application Support/default.store` |
| Job history | `~/Library/Application Support/Harbor/jobs.json` (last 200, 0600) |
| Job logs | `~/Library/Application Support/Harbor/Logs/*.log` (0600) |
| Secrets | Keychain, service `com.fashmuyhee.Harbor` |

## Development

- SwiftUI + SwiftData, Swift 6, no third-party dependencies.
- The Xcode project uses a synchronized folder group, so any file under
  `Harbor/` is compiled. You don't need to edit the project file.
- Job-queue tests: `tools/job-queue-test/run.sh`.
- App icon: `swift tools/make-app-icon.swift Harbor/Assets.xcassets/AppIcon.appiconset`.
- Design notes and history: [docs/HANDOFF.md](docs/HANDOFF.md).
