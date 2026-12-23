# Quota Bar

Quota Bar puts the weekly limits for Claude, Codex, and Google Antigravity (Gemini) in your Mac menu bar. Click the rings and choose **7d** or **5h** to see how much quota and time remain, and when each limit resets.

<img src="docs/quota-bar-preview.png" width="488" alt="Quota Bar menu showing weekly quota and reset times for Claude, Codex, and Antigravity.">

## Install

Requires macOS 14 or later. Download [QuotaBar-macOS.zip](https://github.com/Decryptu/quota-bar/releases/latest), unzip it, and move **Quota Bar.app** to Applications. The app is ad hoc signed and macOS may require approval in **System Settings → Privacy & Security** on first launch.

Install the quota helper and, for Antigravity, its CLI:

```sh
brew install --cask codexbar
brew install --cask antigravity-cli
```

Quota Bar reads usage from your existing sign-ins through the CodexBar CLI. Claude limit resets are the exception: see [Limit Resets](#limit-resets). CodexBar's menu bar app can stay closed. If Antigravity usage is missing, run `agy` in Terminal to sign in. Enable **Open at Login** in Quota Bar to start it automatically.

## Limit Resets

When Claude or Codex gives you a free limit reset, Quota Bar shows how many you have and when the next one expires. Click **Use…** to spend one: a confirmation dialog shows your current usage first, and Cancel is the default button. Quota Bar sends one request per confirmation, through your existing Claude Code or Codex CLI sign-in, and never uses a reset on its own. Antigravity doesn't offer resets.

CodexBar doesn't report Claude resets, so Quota Bar checks for them itself. On every refresh (every five minutes), it reads Claude Code's OAuth token from your Keychain and sends it to `api.anthropic.com`, identifying itself as Claude Code because resets are only reported to it. The token isn't stored, refreshed, or sent anywhere else. Turn off **Claude Limit Resets** in the menu to stop this check.

## Quota Warm-up

Turn on **Quota Warm-up** in the Quota Bar menu to start supported five-hour windows while they’re idle. Quota Bar sends a short prompt through your signed-in provider CLI, which counts toward your quota. The feature is off by default.

If you start work at noon and hit the limit at 2 pm, your quota resets at 5 pm. With a 10 am warm-up, it resets at 3 pm, cutting the wait from **three hours to one**.

![Claude Meter chart comparing a three-hour wait without warm-up to a one-hour wait with a two-hour head start.](https://github.com/user-attachments/assets/cd911223-42c7-44a6-801c-5c935d8c8391)

## Build

Building requires Xcode: the Command Line Tools alone don't include the SwiftUI macros. Run `./build.sh` to build `dist/Quota Bar.app`, and `swift test` to run the tests.
