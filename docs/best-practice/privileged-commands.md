# Privileged commands from a non-sandboxed menu bar app

Date: 2026-12-01. Applies to Crisp (Swift 6, deployment target macOS 14, built on the macOS 26 and 27 SDKs, Developer ID signed and notarized, not sandboxed, LSUIElement). Serves the bug that `HiDPIService.executePrivilegedCommand` runs `NSAppleScript` with `do shell script ... with administrator privileges` on the main thread and blocks the CGEventTap and display handling until the user answers the dialog. Check it again after 2027-06-01.

## Question

How does Crisp run an occasional root write (a display override plist, a symlink in /usr/local/bin) without blocking the main thread, with the smallest correct change, and with a dialog that names Crisp if possible?

## Answers

1. Thread safety. The current NSAppleScript reference page (read from Apple's page data, 2026-12-01) has no threading note. The Mac OS X 10.6 AppleScript release notes say "OSA and AppleScript are now thread-safe: they may be safely called on a non-main thread or from multiple threads without any locking in the client code. This also applies to NSAppleScript", and add that one script should not be manipulated from several threads at once (https://developer.apple.com/library/archive/releasenotes/AppleScript/RN-AppleScript/RN-10_6/RN-10_6.html, 2009). Against that, Apple's old Thread Safety Summary lists NSAppleScript as main-thread only; I saw this only quoted in a forum thread from 2018 (https://developer.apple.com/forums/thread/103443, no Apple staff reply). I found no DTS statement that settles it. The reading that fits both: a background thread is allowed if one thread owns the script object and calls are serialised. Not verified: the quoted Quinn advice to "serialise that work" came from a search summary, not from a page I read.

2. Child process. Quinn (DTS, Dec 2021) told a developer whose Node app ran `osascript` that the prompt title became "osascript" on Monterey: "`osascript` was intended for folks writing shell scripts, not as an API for use by apps. If you want to run an AppleScript from your app, use the `NSAppleScript` API" (https://developer.apple.com/forums/thread/695616). So a `Process` child shows "osascript" (inferred from that report; he did not state the cause). His privilege escalation thread, edited 2025-03-24, also says sudo, authopen and osascript are "not appropriate to use as API" (https://developer.apple.com/forums/thread/708765).

3. In-process NSAppleScript. Quinn's same thread lists `do shell script` with administrator privileges, called through NSAppleScript, as a supported one-shot route for "an ad hoc solution to distribute to a limited audience". I found no Apple page that says what the dialog names, and no deprecation of the command. Not verified: that the dialog names Crisp (likely, by contrast with answer 2), that it works unchanged on macOS 26 and 27, and whether any TCC prompt appears. `do shell script` sends no Apple event to another app, so I expect none.

4. Apple's current recommendation (same thread, 2025-03-24). One-shot and widely distributed: `SMJobSubmit` in the system launchd domain (deprecated since 10.10, but Sparkle uses it, so unlikely to break). One-shot, limited audience: AppleScript or `AuthorizationExecuteWithPrivileges` (deprecated since 10.7, "do not use it in a widely distributed product"). Ongoing privileges: `SMAppService.daemon` (macOS 13 and later). Honest cost of the daemon: a second executable target in the bundle, a launchd plist, an XPC interface with client authorisation, signing of both, and the user must approve it in Login Items. That is large for two rare writes. Quinn's thread does not say whether the SMJobSubmit dialog names the app.

5. `NSUserAppleScriptTask` is documented as running user-supplied scripts outside the app's sandbox, "if any", and for a sandboxed app the script must live in the app's Application Scripts folder (https://developer.apple.com/documentation/foundation/nsuserapplescripttask, page data read 2026-12-01). It is asynchronous. It is not meant for scripts built into the app, and the page does not say what a non-sandboxed app gets or what the dialog names. It adds a file install step and does not fit.

## Recommendation

Next release: keep NSAppleScript, but move the call off the main thread. Create the `NSAppleScript` object and call `executeAndReturnError` inside one dedicated serial `DispatchQueue`, never share the object, and make `executePrivilegedCommand` async through a checked continuation (its four call sites, in HiDPIService and CrispctlInstaller, then await it). Do not switch to `Process` plus osascript: it makes the dialog say "osascript". Gate the release on a live test: dialog text on macOS 27 and the 14 and 15 VMs, answer after more than a minute with brightness keys still working during the wait, deny and cancel paths, and two requests in a row.

Longer term: if privileged writes grow beyond these two, use `SMAppService.daemon`. Do not adopt `AuthorizationExecuteWithPrivileges`. Consider removing the need: the /usr/local/bin link could move to a user-writable path, which needs no root.

## Measured

2026-12-01, macOS 27.2 on an M4 Max, a dev build with the recommendation in place: the dialog opened from the serial queue reads "Allow administrator access for "Crisp"?", and while it stayed open for over a minute Crisp answered `crispctl display list` in 20 to 43 ms each time. Cancel closed it normally. The dev build was not notarized, so the dialog also said Apple could not verify the app; a notarized release does not show that line.

## What stays unknown

The dialog text on macOS 14, 15 and 26 (the two VMs cover 14 and 15). The current Thread Safety Summary wording.

## Sources (accessed 2026-12-01)

- Apple, NSAppleScript: https://developer.apple.com/documentation/foundation/nsapplescript
- Apple, NSUserAppleScriptTask: https://developer.apple.com/documentation/foundation/nsuserapplescripttask
- Apple, AppleScript release notes 10.6 (2009): https://developer.apple.com/library/archive/releasenotes/AppleScript/RN-AppleScript/RN-10_6/RN-10_6.html
- Apple Developer Forums, BSD Privilege Escalation on macOS (Quinn, 2022, edited 2025-03-24): https://developer.apple.com/forums/thread/708765
- Apple Developer Forums, Change the title of the prompt for asking administrative privileges (Nov and Dec 2021): https://developer.apple.com/forums/thread/695616
- Apple Developer Forums, One-time privilege escalation in non-sandboxed apps (Nov 2024): https://developer.apple.com/forums/thread/768765
- Apple Developer Forums, Why NSAppleScript is thread-safety but used only from main-thread? (2018): https://developer.apple.com/forums/thread/103443
