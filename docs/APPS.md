# Apps

Pingu's apps are SwiftUI apps for macOS, iOS and watchOS in `apps/pingu/`. There is no App Store build: you build them under your own Apple developer account, so the bundle IDs, push key and TestFlight group are yours.

| App | What it does |
|---|---|
| Mac | Threads by bot, Inbox, Routines, question cards, attachments, voice notes, reactions, and a capture shortcut for sending a window or screenshot. While you use it, iPhone alerts are held so you're not notified twice. |
| iPhone | The same, plus push notifications. A question's options appear as buttons on its notification, so you can answer without opening the app. |
| Apple Watch | The lead bot's thread and the Inbox at a glance, voice replies, and a New chat page that starts a lead-bot chat by voice. A watch-face button (and a Control Center control) opens New chat already recording. It talks only to the iPhone app, never to the server. |

The apps need macOS 26, iOS 26 and watchOS 26, and Xcode with those SDKs. Builds happen on a Mac; the host can be Linux.

## 1. Say who is building

The project reads a gitignored `apps/pingu/Config/Local.xcconfig`. Write it from your `pingu.env` (or the environment):

```
PINGU_APPLE_TEAM_ID=ABCDE12345 PINGU_BUNDLE_PREFIX=com.example.alex \
  apps/pingu/Tools/make-local-xcconfig.sh
```

| Key | Meaning |
|---|---|
| `PINGU_APPLE_TEAM_ID` | Your 10-character team ID from developer.apple.com. Empty builds unsigned or for the simulator only. |
| `PINGU_BUNDLE_PREFIX` | Required. The Mac app is `<prefix>.pingu`, the iPhone app `<prefix>.pingu.ios`, the watch app `<prefix>.pingu.ios.watchkitapp` and its watch-face widgets `<prefix>.pingu.ios.watchkitapp.widgets`. |
| `PINGU_DEFAULT_SERVER_URL` | The server the app uses until you change it in Settings. Empty: it asks on first launch. |
| `PINGU_COPYRIGHT` | Shown in the Mac app's About window. |

Or copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and fill it in by hand. In `.xcconfig` files `//` starts a comment, so write a URL as `https:/$()/pingu-box.example:7470`.

## 2. Generate the project and build

```
cd apps/pingu
Tools/xcodegen.sh                 # writes Pingu.xcodeproj (needs xcodegen)
open Pingu.xcodeproj
```

Build the `Pingu` scheme for the Mac and `PinguiOS` for the iPhone (the watch app is embedded in it). From the command line, `Tools/install-mac.sh` builds a Release Mac app, installs it in `/Applications` and relaunches it.

Signing needs the GUI session's keychain. Over ssh, run builds through `Tools/gui-build.sh <log-name> <xcodebuild args…>`, which runs `xcodebuild` inside the logged-in session.

## 3. Push notifications

Push goes from the host straight to Apple's APNs with a token-based key:

1. In your Apple developer account, create a key with **Apple Push Notifications service** enabled. Download the `.p8` once.
2. Copy it to the host's data dir: `secrets/AuthKey_<KEYID>.p8`, mode 0600.
3. In `pingu.env`:

   ```
   PINGU_APNS_KEY_PATH=~/.pingu/secrets/AuthKey_ABC123DEFG.p8
   PINGU_APNS_KEY_ID=ABC123DEFG
   PINGU_APNS_TEAM_ID=ABCDE12345
   ```

4. Deploy the server, open the app once so it registers its device token, then test:

   ```
   curl -s -X POST http://127.0.0.1:7470/api/push/test -H 'content-type: application/json' -d '{}'
   ```

Debug builds register as development and use APNs' sandbox; TestFlight and Release builds use production. The server picks the right one per device.

What triggers a push: a thread flagged for you (`NEEDS_OWNER`, a question card, a failure), and alarms (`🚨` titles, sent as time-sensitive). A reply to something you wrote in the last 10 minutes only updates the badge. The badge is your Inbox count.

## 4. Getting the iPhone app onto your phone

**TestFlight** (recommended: updates arrive wherever the phone is):

1. Create the app record in App Store Connect for `<prefix>.pingu.ios` (only the account holder can).
2. Create an App Store Connect API key and put its details in a file outside the repo, named by `PINGU_ASC_ENV` (`ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_PATH`).
3. Set `PINGU_TESTFLIGHT_TESTER` to your Apple ID email. `scripts/testflight-setup.sh` creates an internal testing group that gets every build, with you in it (it uses the `asc` CLI, and exits 3 until the app record exists).
4. Ship: `scripts/deploy-apps.sh ios`.

**Cable** fallback: `scripts/deploy-apps.sh ios-local` installs on the phone with `devicectl` (`PINGU_IOS_DEVICE` is its ID from `xcrun devicectl list devices`).

## 5. Building from the host

If the host is a Linux box, `scripts/deploy-apps.sh [mac|ios|both|ios-local]` drives a build Mac over ssh:

- `PINGU_BUILD_HOST` is the Mac's ssh alias. The repo is copied to `~/pingu-build/pingu` there (`PINGU_BUILD_DIR`), outside `Documents`, because macOS asks for permission before Xcode reads `Documents` and an unattended Mac can't answer.
- It refuses to build uncommitted changes in `apps/pingu`, so what ships is always a commit.
- The Mac app is installed on the build Mac; the iPhone build number is the UTC time (`YYYYMMDDHHMM`).
- Each deploy is logged in `state/pingu/deploys.log`.

## Connecting

On first launch, enter the server address: `https://<the host's MagicDNS name>:7470`. The device must be on your tailnet and signed in to Tailscale as one of the logins in `PINGU_ALLOWED_LOGINS`. There's nothing else to sign in to; Tailscale is the authentication.

## Tests

```
apps/pingu/Tests/run.sh           # message store tests, needs only swiftc
```

UI tests live in `apps/pingu/iOSUITests/`.
