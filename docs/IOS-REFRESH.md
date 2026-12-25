# Trunkline Refresh

Apple's [Personal Team provisioning profiles](https://developer.apple.com/help/account/basics/about-your-developer-account/) last seven days from issue. This helper automates the same development rebuild and in-place install you would normally do in Xcode. Apple still decides when a replacement profile is issued. An uninterrupted week away from this Mac can still leave you without access.

## Setup

1. Build and run Trunkline on each device once through Xcode. Keep the same team in Config/Local.xcconfig, the same bundle ID and the generated Xcode project. Enable Developer Mode and pair each device with this Mac. Use a cable or enable wireless development in Xcode.
2. In a Debug build on Mac, open **Settings → Device Refresh → Set Up** or double-click **Trunkline Refresh.command** in the project. Choose one or both devices. Each selected type needs exactly one paired physical device at setup. Their identifiers are saved locally. Other devices will never be added automatically.
3. Keep the Mac logged in with Xcode signed into the Personal Team. Unlock the device nearby for the initial build. Updating can interrupt an active session. Reopen the command to see the last confirmed expiry or stop the job.

Enabling takes a snapshot of the current source, generated project, dependencies and signing configuration. Future edits stay out of scheduled builds. Enable again after intentionally changing the app version or switching source revisions. Old snapshots remain local. If the installed version or build number differs, the helper skips the update. Different edits with identical version numbers cannot be distinguished. The helper never uninstalls an app or signs in to Apple on your behalf.

## How it runs

A per-user LaunchAgent checks at login and hourly while the Mac is awake. After the initial installation it attempts renewal during the last 48 hours. Xcode uses automatic signing. The helper checks the signed app, team, bundle identifier, allowed device and embedded expiration. A reused profile with no extension triggers a four-hour retry. Unreachable or locked devices retry on the next check. It requests a local notification when a problem persists within 24 hours of expiry or the initial install is unconfirmed. Notifications depend on macOS settings.

The reported date belongs to the last install the helper confirmed. Installing a different build manually can make it stale. If Xcode cannot renew, check the private build log, account session and pairing. The iPad and iPhone do not need to be reachable at the same time. A remote Trunkline session alone does not establish a wireless Xcode pairing.

## Command line

Run from the project root.

```sh
/usr/bin/python3 Scripts/refresh_ios.py enable --devices iPad iPhone
/usr/bin/python3 Scripts/refresh_ios.py status
/usr/bin/python3 Scripts/refresh_ios.py run
/usr/bin/python3 Scripts/refresh_ios.py disable
```

Disable unloads the agent and removes its plist. It leaves installed apps and local files alone. Snapshots, build logs, identifiers and state live under `~/Library/com.trunkline.refresh-ios`. Keep this directory private. After disabling, it can be removed without changing the development project.
