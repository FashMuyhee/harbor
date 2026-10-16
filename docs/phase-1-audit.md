# Harbor — Phase 1 repo audit

Date: 2026-10-16. Read-only. Nothing in any app repo was changed.

## Scope

| Repo | Role | Expo | Checked-out branch | Working tree |
|---|---|---|---|---|
| `~/Codes/work/teleops-mobile` | **Pilot** | SDK **58** (`expo ~58.0.13`) | `chore/expo-sdk-58-stable` | 5 modified + 1 renamed (SDK 58 bump in progress) |
| `~/Codes/work/luckygridbet-mobile` | Phase 8 | SDK **58** | `sdk-update` | untracked `lucky-grid-production.aab` at repo root |
| `~/Codes/work/teleops-store-screenshots`, `telops-api` | Not Expo apps | — | — | Out of scope |

The spec assumes SDK 53, but both apps are on SDK 58. Nothing in the plan depends on 53. The only practical effect is that the `eas-cli` version needs to support SDK 58.

## Machine toolchain (as seen from `zsh -lc`, the same shell Harbor will use)

| Tool | Status |
|---|---|
| Xcode | 27.0 ✅ |
| CocoaPods, fastlane | ✅ (Homebrew) |
| JDK | 17.0.20 ✅ |
| Android SDK | `~/Library/Android/sdk` present, but **`ANDROID_HOME` is unset** in the login shell ⚠️ |
| `eas-cli` | **Not installed** (not global and not a devDependency in either repo) ❌ |
| Node | The login shell resolves **`/opt/homebrew/bin/node`**, while your interactive terminal uses **fnm**. fnm is initialised in `.zshrc`, which `zsh -l` doesn't read. ⚠️ |

---

## teleops-mobile (pilot)

### Version source
- One source of truth already exists: **`version.config.js`** (CommonJS) with `version.config.d.ts`. `app.config.ts` imports `VERSION`, `IOS_BUILD_NUMBER`, `ANDROID_VERSION_CODE`, and `RUNTIME_VERSION` from it.
- Current values: `2.1.2`, iOS `65`, Android `61`, runtime `"2.1.2"` (a literal that is bumped by hand).
- `package.json` `version` is `1.0.0` and isn't used.
- The runtime display string (`src/utils/appVersion.ts`) reads the native version and falls back to `expoConfig.version`.

**Plan:** move the four values into `app.version.json`. `version.config.js` then becomes a thin reader of that file, so `app.config.ts` and its imports stay the same, and scripts edit JSON instead of JS. Change `RUNTIME_VERSION` to `RUNTIME_OVERRIDE ?? { policy: "appVersion" }`. For 2.1.2 this produces the same runtime string, `"2.1.2"`, so existing installs keep getting OTAs.

### `eas.json`
| Field | Now | Needed |
|---|---|---|
| `cli.appVersionSource` | `remote` | `local` |
| `build.production.autoIncrement` | `true` | removed |
| `submit.production.ios` | `ascAppId: 6740001569` only | add `ascApiKeyPath`/`ascApiKeyId`/`ascApiKeyIssuerId`, read from env |
| `submit.production.android` | `serviceAccountKeyPath: ./tele-ops-app-service-account.json`, `track: production` | Keep. The file is gitignored ✅. Track already matches your answer (production, 100%). |
| channels | `development`, `preview`, `production` | the spec's `staging` maps to the existing **`preview`** channel/profile (see question C) |

⚠️ **Build-number drift.** With `appVersionSource: remote`, EAS has been ignoring the local `65`/`61` and incrementing its own counter. Before switching to `local`, I'll run `eas build:version:get -p all` and set `app.version.json` to at least the remote values. Otherwise the next upload is rejected for a duplicate build number.

### Git state, the biggest blocker
- **No git tags** and **no `release/*` branches** exist.
- **Releases are cut from `dev`, not `main`.** `dev` is 5 commits ahead of `main` and holds `chore(release): bump to 2.1.2` and the store-update feature. `main` has never had the 2.1.2 bump.
- The current branch has uncommitted SDK 58 work. `release.sh`'s clean-tree preflight would stop here, which is correct behaviour.

Bootstrap needed: tag `v2.1.2` and create `release/2.1.2` at the commit that produced the live 2.1.2 binaries, which is probably `9cf1156`. Without that, `ota.sh` has nothing to target.

### Existing update code: richer than the spec assumes
Under `src/features/updates/`, mounted in `src/app/_layout.tsx`:

- **`UpdateGate` already exists**, but it's the *OTA* gate. It is **blocking for every update** ("the updates protocol carries no mandatory flag, so every update is treated as blocking"). It's hidden during calls and traps Android back.
- **Boot OTA check** (`useAppBoot`) under the splash with a **2.5 s** timeout. The spec says 4 s. `checkAutomatically: ON_ERROR_RECOVERY`, so the app does its own checks, with a 5-minute throttle shared via `lib/ota-check.ts`.
- **`StoreUpdateHost` → `useStoreUpdate` → `lib/store-update-check.ts`**, backed by a local Expo module `src/lib/teleops-store-update` (Kotlin + Swift):
  - Android: Play in-app updates. It uses the **immediate** flow whenever Play allows it (already shown on every launch) and falls back to flexible with a 24 h snooze.
  - iOS: iTunes lookup → native `UIAlertController` → `SKStoreProductViewController`. "Not now" snoozes **24 h**; the spec says 3 days.
  - Waits for boot, no active call, no lock screen, the OTA gate being down, and a free root-prompt lock.

**How the spec maps onto this (extend, don't replace):**
- 6.1 policy: add a policy fetch to `store-update-check.ts`. Below `minSupported`, iOS uses an alert with **no cancel action** and Android uses immediate with no flexible fallback. Below `latest`, the current behaviour stays, with the snooze changed to a configurable 3 days. If the fetch fails, behaviour stays exactly as it is today.
- 6.2 critical OTA: change the existing `UpdateGate` so it **only blocks when `otaCritical`** is true. Otherwise the update downloads silently and applies on next launch. Raise the boot timeout to 4 s. **This is a behaviour change:** today every OTA blocks.
- 6.3 OTA label: there's **no analytics SDK** in teleops (no Sentry, Firebase Analytics, or PostHog), so "send to analytics" has nowhere to go yet. The label can still be shown next to `APP_VERSION_LABEL`.

### Firebase
`@react-native-firebase/app` + `messaging` are present, but registered **only when both config files exist** (Android FCM for call ringing). `@react-native-firebase/remote-config` isn't installed, and adding it means a native rebuild.

---

## luckygridbet-mobile (phase 8; noted now so the pilot design doesn't paint us into a corner)

- **Version:** a literal `"0.1.0"` in `app.config.ts`. `package.json` is also `0.1.0`. No build numbers are in config; EAS remote versioning owns them. `runtimeVersion` is already `{ policy: "appVersion" }` ✅.
- **`eas.json`:** `remote` + `autoIncrement`, the same as teleops. Submit is Android-only (`production`, `releaseStatus: draft`). There's no iOS submit block.
- **Critical OTA already exists, in a better form:** `extra.otaCriticalIndex`, a counter bumped by `npm run update:prod:critical`. An update is critical when its counter is *higher than the running bundle's*, so a device that skipped a critical update still treats any later update as critical. The spec's boolean `otaCritical` would lose that. **I recommend teleops adopt the counter and that Harbor's `--critical` bump it.**
- **Store-update check: not on `main`.** It lives on the unmerged `feat/store-update` branch (`useStoreUpdate.ts`, `modules/store-update`). `main` only has the old APK self-updater, disabled for Play policy. The spec's assumption that every project already has this check doesn't hold here yet.
- Sentry is installed, so the OTA label can go there as a tag.
- No Firebase at all.
- `lucky-grid-production.aab` sits untracked at the repo root and isn't gitignored, so it's easy to commit by accident.

---

## Blockers and decisions needed

| # | Item | Proposed resolution |
|---|---|---|
| A | `eas-cli` missing | `npm i -g eas-cli` (or add as a devDependency so scripts use `npx eas`; this is better for CI later) |
| B | Login-shell PATH ≠ your terminal (fnm, `ANDROID_HOME`) | Move `fnm env` + `ANDROID_HOME` into `~/.zprofile`, or have Harbor run `zsh -lic`. I'd use `.zprofile`: CI-like, no interactive-shell side effects. |
| C | Spec's `staging` channel | Reuse the existing **`preview`** channel/profile (it already exists, with `internal` distribution) |
| D | Release base branch | Spec says `main`; teleops ships from `dev`. **Which should `release.sh` require?** |
| E | Bootstrap `v2.1.2` / `release/2.1.2` | At `9cf1156`, if that commit is what's live on both stores |
| F | Uncommitted SDK 58 work on teleops | Commit/merge it first; Phase 2 edits `app.config.ts` and `eas.json` and shouldn't mix with it |
| G | Firebase Remote Config for the policy | Use **one dedicated Firebase project** for both apps (luckygrid has no Firebase; teleops' Firebase is conditional). Apps read it with the Remote Config **REST fetch** endpoint from JS, so there's **no native dependency and no rebuild**. Harbor writes it with the same service-account RS256 signer it needs for Play. |
| H | Critical flag: boolean vs counter | Adopt luckygrid's counter for both |
| I | teleops OTA gate becomes non-blocking for normal updates | Confirm this behaviour change is wanted |
| J | No analytics in teleops | Skip "send to analytics" for teleops, or say which SDK to add |
