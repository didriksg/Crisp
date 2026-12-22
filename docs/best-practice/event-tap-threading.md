# Servicing a consuming event tap off the main thread

Date: 2026-12-21. Applies to Crisp (Swift 6 language mode, deployment target macOS 14, runs on 14, 15, 26 and 27; the question comes from macOS 27.3 on Apple Silicon). Check it again after 2027-06-21. Labels: "Source" means a cited document or source file, "Inference" means my reading, not stated by a source, "Not confirmed" means I looked and found nothing. No test was run for this note, and no Crisp code was changed.

## Recommendation for Crisp

Service the tap on a dedicated `Thread` with its own run loop, not on the main run loop. Apple says the callback runs on the run loop the tap source is added to, and that its thread safety is defined by that run loop, so choosing the run loop is the supported way to choose the thread (sources 1 and 2). The one app I found that does this for a tap that consumes events (AltTab) uses a `.userInteractive` thread (source 12).

Make the consume decision from a snapshot, not from main-actor state. The main thread builds an immutable `Sendable` struct (displays with ids, bounds and built-in flag, the brightness target setting, the selected UUIDs, which displays own the current audio output and have DDC volume) and stores it in an `OSAllocatedUnfairLock` that the tap callback reads. `OSAllocatedUnfairLock` is available from macOS 13 and is `Sendable` (source 9). `Mutex` needs macOS 15, so it cannot be used with a macOS 14 target (source 10). The callback decides, returns `nil` or the event, and hands the action to the main thread with `DispatchQueue.main.async`. It never waits on the main thread (a counter example is source 11, MonitorControl's tap library, which uses a background run loop but calls `DispatchQueue.main.sync` in the callback, so it still stalls with the main thread).

Keep today's rules: do not re-enable inside the callback, tear the tap down and re-arm after the settle delay (BrightnessKeyService.swift lines 228 to 242), and pass the event through when the snapshot is missing or unsure (line 313 to 315, issue #12). Moving the tap off the main thread does not fix the permission-revoke system hang (section 5), so keep the trust watchdog.

## What Crisp does, and where it differs (2026-12-22)

Crisp follows the first part: the tap is serviced on its own `.userInteractive` thread that lives for the whole process. It does not follow the snapshot part, on purpose.

The callback classifies the event on the tap thread. A key event is read through Core Graphics fields only. A system-defined event is read through `NSEvent(cgEvent:)` on the tap thread, as SPMediaKeyTap has done on its own tap thread for years (https://raw.githubusercontent.com/nevyn/SPMediaKeyTap/master/SPMediaKeyTap.m, `tapEventCallback2`); an `NSEvent` is never made from a key event there, because that reads the keyboard layout, which is main-thread work. Everything that is not a brightness, volume or mute key-down returns at once.

A brightness, volume or mute key-down is answered on the main thread, and the tap thread waits at most 0.2 s for the main thread to start on it (`BrightnessKeyService.consumes`, `Models/KeyPressAnswer`). If the main thread does not start in time, the press gets the answer its kind (brightness, or volume and mute) got the last time: taken, and the main thread steps the display when it is free again, or left to macOS. Later presses get that answer with no wait until the main thread runs again, so one stall costs one wait of 0.2 s. At most four taken presses are kept for the main thread; a held key repeats, and without a limit a long stall would end in dozens of steps at once.

Why not the snapshot: it has to be rebuilt at every display, setting and audio change, and the audio part has no confirmed signal (section 3), so a missed update would route a key wrongly with no sign. The bounded wait keeps the routing code that is already tested in the field, and keeps `NSEvent.mouseLocation`, `NSScreen.screens` and the CoreAudio reads on the main thread. The cost: during a main-thread stall longer than 0.2 s the answer can be stale. A press that was taken this way has no event left to pass on, so when the main thread is free Crisp steps the display under the pointer itself, the built-in too (the path the keyboard shortcuts use). If the last press was left to macOS (the pointer was on the built-in, or no press was answered since the tap was armed) and the pointer is now on an external display, the press goes to macOS, which steps the built-in. Decided with Didrik on 2026-12-22 (option B of three).

Measured on 2026-12-22 with a temporary trigger that blocks the main thread for 3 s and a probe that posts F20 key-downs every 200 ms and times them to a tap after the session taps. With the tap on the main run loop: about 2 ms per key normally; during the stall one key came 2.9 s late and the next four were lost, then the system disabled the tap. With the tap on its own thread: about 2 ms normally and during the stall, none lost.

## 1. Is a dedicated thread with its own run loop the way to service a tap

Source: the `CGEvent.h` header in the macOS 27.2 SDK says "The event tap callback runs from the CFRunLoop to which the tap CFMachPort is added as a source. Thread safety is defined by the CFRunLoop and its environment." Apple's documentation page for `CGEvent.tapCreate` says the same: "Your callback function is invoked from the run loop to which the event tap is added as a source. The thread safety of the callback is defined by the run loop's environment." https://developer.apple.com/documentation/coregraphics/cgevent/tapcreate(tap:place:options:eventsofinterest:callback:userinfo:).md (source 1) and `/Library/Developer/CommandLineTools/SDKs/MacOSX27.2.sdk/System/Library/Frameworks/CoreGraphics.framework/Versions/A/Headers/CGEvent.h` (source 2).

Source: Apple does not say a dedicated thread is required or recommended, and states no QoS or priority for it. I found no Apple text on either. The Apple pages only say which run loop services the callback.

Source: AltTab (lwouis/alt-tab-macos) puts its keyboard taps on a background thread. `BackgroundWork.swift` says "we use Threads when the APIs we observe require a RunLoop (e.g. CGEvent.tapCreate ...)" and "we listen to as any keyboard events as possible on a background thread, as it's more available/reliable than the main thread". The thread is `BackgroundThreadWithRunLoop("inputDevices", .userInteractive)`, and `KeyboardEvents.swift` adds the tap source to that run loop with `CFRunLoopAddSource(BackgroundWork.keyboardAndMouseAndTrackpadEventsThread.runLoop, ...)`. https://raw.githubusercontent.com/lwouis/alt-tab-macos/master/src/util/BackgroundWork.swift and https://raw.githubusercontent.com/lwouis/alt-tab-macos/master/src/events/KeyboardEvents.swift (source 12). Its permanent tap is passive (`.listenOnly`); its Esc tap is an active `.defaultTap` on `cghidEventTap` that returns `nil` from the callback and calls `DispatchQueue.main.async` for the work, and it is created disabled and enabled only while needed, to keep an active tap out of normal typing (same file, comments on `escapeEventTap`).

Source: the Rust crate `keytap` spawns a named worker thread, creates the tap there, adds the source to that thread's run loop, enables the tap and blocks in `CFRunLoop::run()`; shutdown stops the run loop and joins the thread. https://docs.rs/crate/keytap/0.3.0/source/src/platform/macos/tap.rs (source 13). It does not handle the disabled events.

Source: Hammerspoon adds its tap to the main run loop: `CFRunLoopAddSource(CFRunLoopGetMain(), ...)` in common modes. https://raw.githubusercontent.com/Hammerspoon/hammerspoon/master/extensions/eventtap/libeventtap.m (source 14). So main-run-loop taps are common, and Crisp's current layout is not unusual, but those apps keep the callback short.

Source: MonitorControl's `MediaKeyTap` library creates a `DispatchQueue`, runs `CFRunLoopAddSource` and `CFRunLoopRun()` inside it, and starts `tapCreate` with `.cgSessionEventTap`, `.headInsertEventTap`, `.defaultTap` for the media keys. https://raw.githubusercontent.com/MonitorControl/MediaKeyTap/master/MediaKeyTap/MediaKeyTapInternals.swift (source 11). Its callback runs `return DispatchQueue.main.sync { self.handle(...) }`, so the background run loop does not remove the main-thread dependency.

Source: I did not read skhd, Karabiner-Elements or Rectangle source. Searches did not return skhd's tap setup. Karabiner and Rectangle are not confirmed here (see the list at the end).

Inference: a `Thread` that you own is a better host than a GCD queue running `CFRunLoopRun()` as MediaKeyTap does, because a run loop that never returns holds a GCD worker for good. For QoS, `.userInteractive` (AltTab's choice) is the sensible value, because the thread stands in the path of every key press. No Apple text confirms it.

## 2. Timeout length and re-enabling

Source: the header says "Taps are normally enabled when created. If a tap becomes unresponsive or a user requests taps be disabled, an appropriate `kCGEventTapDisabled...' event is passed to the registered CGEventTapCallBack function. An event tap may be re-enabled by calling this function." (source 2). Apple's page for `CGEventType.tapDisabledByTimeout` says only "Specifies an event indicating the event tap is disabled because of timeout." https://developer.apple.com/documentation/coregraphics/cgeventtype/tapdisabledbytimeout.md (source 3).

Source: no Apple page, header or forum answer that I found gives the timeout in seconds. Not confirmed. The "about 1 s" in Crisp's own comment on the trust watchdog (BrightnessKeyService.swift line 199) is a note from the Crisp code, not a cited source.

Source: re-enabling in the callback is the common practice. Hammerspoon calls `CGEventTapEnable(tap, true)` on either disabled type and returns the event (source 14). MediaKeyTap re-enables on `tapDisabledByTimeout` (source 11). AltTab calls `reEnableTapIfNeeded`, which checks `CGEvent.tapIsEnabled` and then `tapEnable` (source 12). A 2010 Cocoa-dev thread and an accessibility-dev post from 2011 say the same: https://lists.apple.com/archives/accessibility-dev/2011/Mar/msg00014.html (source 15).

Source: re-enabling blindly has a known danger when permission was revoked. In Apple Developer Forums thread 744440 the poster says that after a revocation the callback gets periodic `tapDisabledByTimeout` events with no error, and that something delays event delivery. Apple's DTS engineer there points to `CGPreflightListenEventAccess` and `CGPreflightPostEventAccess` as the permission checks, and does not discuss the timeouts. https://developer.apple.com/forums/thread/744440 (source 6).

Source: Crisp's own code does not re-enable in the callback, because after a revoke `AXIsProcessTrusted()` keeps returning true for a second or two and re-enabling then froze clicks (BrightnessKeyService.swift lines 228 to 230). That is a finding from Crisp's own testing and I did not find it in a public source.

Inference: with a consuming tap, a slow callback delays every key press until it returns, so the cost of a stall is the stall length, up to the timeout. Moving the callback off the main thread removes the main thread's stalls from that path, but not stalls of the tap thread itself, so the tap thread must do no I/O, no CoreAudio calls and no AppKit work.

## 3. A callback that must decide synchronously without the main thread

Source: the callback's contract is that it returns the event, a new event, or `NULL` to delete it, and for an active filter that return value is what decides consumption. https://developer.apple.com/documentation/coregraphics/cgeventtapcallback.md (source 4). Nothing in Apple's text allows an asynchronous answer, so the decision must be made before the callback returns.

Source: AltTab does this for its Esc tap. The callback reads static state (`anyShortcutUsesEscape` and the session flag) set elsewhere, returns `nil` to absorb the key, and calls `DispatchQueue.main.async` for the work (source 12). That is the closest public example I found to the pattern below. Note it reads plain static variables, not a lock, so I would not copy its synchronisation.

Inference (the pattern): the main thread owns the truth and publishes a value-type snapshot into a lock-protected box on every change. The tap thread takes the lock, copies the struct, releases the lock and decides from the copy. The action goes to the main thread with `DispatchQueue.main.async`. Two properties follow. The callback holds the lock only for a copy, so the main thread can never keep it waiting for long. The decision is allowed to be a few milliseconds stale, so the rule must be "pass through when the snapshot cannot say". This matches the existing fail-safe in Crisp (line 313 to 315).

Inference: the snapshot must be rebuilt on every event that changes an input of the decision: a display reconfiguration (connect, disconnect, mirror, HDR or mode changes that alter ids or bounds), a change of `brightnessKeyTarget`, `brightnessKeySelectedDisplayUUIDs`, `volumeKeyTarget` or `volumeKeySelectedDisplayUUIDs`, a change of the default audio output device or its transport, and a change of a display's `volumeSupported` or DDC state. The audio inputs are the weak point: today `volumeKeyTargets` queries CoreAudio on every press (VolumeService.swift lines 146 to 176). Moving that into a snapshot needs a property listener on `kAudioHardwarePropertyDefaultOutputDevice`, and I did not verify that CoreAudio reports every change that routeVolumePress needs (for example a display's audio device appearing or its volume control changing).

Inference: the pointer position needs a thread-safe source. `NSEvent.mouseLocation` and `NSScreen.screens` are AppKit calls that the code now makes on main. Whether they are safe off the main thread is Not confirmed. A safer plan is to hold each display's bounds in the snapshot in Core Graphics coordinates and take the pointer from the event (`event.location`) or `CGEvent(source: nil)?.location`, which are Core Graphics values. Whether a system-defined media key event carries a usable location is Not confirmed and must be measured before this is relied on.

## 4. Swift 6 specifics

Source: `OSAllocatedUnfairLock` is available from macOS 13.0, conforms to `Sendable`, protects state passed to `init(initialState:)` and is used through `withLock`. Apple warns it is not recursive, and that `lock()` and `unlock()` must run on the same thread. https://developer.apple.com/documentation/os/osallocatedunfairlock.md (source 9). It has `withLockIfAvailable`, which returns `nil` when the lock is taken (same page).

Source: `Mutex` from the Synchronization framework is available from macOS 15.0 and conforms to `Sendable`. https://developer.apple.com/documentation/synchronization/mutex.md (source 10). With a macOS 14 deployment target it needs `#available` and a fallback, which makes it worse than `OSAllocatedUnfairLock` for this job.

Source: `OSAllocatedUnfairLock` is declared with a `State` generic and the non-`Unchecked` `withLock` closures need the state to be `Sendable` (the page lists both `withLock` and `withLockUnchecked` forms, source 9). So a snapshot struct made only of `Sendable` fields (`UInt32`, `String`, `CGRect`, `Bool`, `Set<String>`, enums) needs no `@unchecked`.

Inference (shape): keep the tap callback and its context out of the `@MainActor` class. A small `final class KeyTapContext: Sendable` holds the `OSAllocatedUnfairLock<KeySnapshot>`, the `heardEvent` flag (also a lock or an atomic-like box, because today the callback writes it on main, lines 245 to 250) and a `@Sendable` closure that posts to main. The C callback reads only this context from `userInfo`. `CGEvent` is not `Sendable`, so the callback must pull what it needs out of it (key code, flags, location) into plain values on the tap thread, and send only those values to the main thread. This removes every `MainActor.assumeIsolated` from the callback.

Inference: no atomics are needed. `Atomic` also lives in the Synchronization framework (macOS 15), and the snapshot is a multi-field struct, so a lock is the simpler fit. I did not check whether `swift-atomics` is available to this project, and I recommend against adding a dependency for it.

Not confirmed: whether `os_unfair_lock` priority donation helps a `.userInteractive` tap thread that waits on a lock held by a lower-QoS main thread. The lock is only held for a struct copy and a struct store, so the window is small either way.

## 5. Known problems

Permission on a background thread: Source: I found no Apple statement that a tap on a background run loop needs a different permission than one on the main run loop. Apple's text says the permission rules are about the process (the `tapCreate` page, source 1, and the header, source 2). Inference: it is the same grant.

Permission model and the macOS 27.3 change: Source: in Apple Developer Forums thread 857997 (macOS 27.3 betas), the Apple DTS engineer says Input Monitoring historically gated `CGEventTap` and Accessibility could also give it, Input Monitoring "lets you see events but not post them" and corresponds to `.listenOnly`, and a separate TCC service `PostEvent` "has never showed up as a separate item in System Settings. Rather, it's always been accounted for under Accessibility". He adds: "The difference now is that Accessibility is reserved for assistive technology products and other products that uses these facilities are listed under System & App Protection Override." He also says 27.3b2 had a bug affecting `PostEvent`, that b3 changes more in this area, and that the area was changing faster than he could track. https://developer.apple.com/forums/thread/857997 (source 5). The thread has no resolution and says nothing about threads. Everything about "Choose Apps" versus "Override System Protections" in Crisp's CLAUDE.md is Crisp's own measurement, not Apple text.

Permission API: Source: Apple's DTS engineer lists `CGPreflightListenEventAccess`, `CGRequestListenEventAccess`, `CGPreflightPostEventAccess` and `CGRequestPostEventAccess` as the checks for a plain event tap, and says Accessibility is needed only for other Accessibility APIs (source 6). In thread 735204 he says the preflight functions do not update while the process runs and recommends accepting a quit and relaunch, and the accepted workaround there is to poll by creating a throwaway default tap and checking for `NULL`. https://developer.apple.com/forums/thread/735204 (source 7). Crisp's watchdog polls `AXIsProcessTrusted()` instead (line 205), which that thread suggests is not the signal for a pure tap on every macOS version.

Revoking permission while a consuming tap is active: Source: thread 844416 reports a system-wide input hang when Accessibility is revoked while an active `.defaultTap` exists, on Sequoia and later, with the tap on the main run loop, and says no `tapDisabledByTimeout` or `tapDisabledByUserInput` callback was seen first. Apple's DTS engineer asked for a bug report with a sysdiagnose, and gave no fix or workaround. https://developer.apple.com/forums/thread/844416 (source 8). Thread 735204 reports the same for a mouse tap, fixed only by restart. Inference: the hang is on the WindowServer side (the thread's logs show WindowServer checking access), so a background tap thread would not remove it. I did not test that.

Sleep and wake: Not confirmed. I found no published statement about a tap's state across sleep, and nothing on whether a tap thread needs a restart. Crisp already treats wake as a re-arm point (see its wake chain), and a dedicated thread should keep that behavior.

Fast user switching: Not confirmed.

Secure Input: Not confirmed. I found no source on how Secure Event Input affects a session tap for the media keys.

Tap stacking: Source: the header says a tap can be placed at head or tail of the list (`.headInsertEventTap` is what Crisp uses, line 96). I found no Apple statement about what a slow tap does to other taps. Inference: since the tap is at the head of the session list and consuming, a slow callback delays the other taps' events too.

## What the callback reads today (BrightnessKeyService.swift)

The callback is `brightnessKeyEventCallback` (lines 9 to 18) calling `handleEventFromCallback` (lines 224 to 290). Everything below is read or written through `MainActor.assumeIsolated` (lines 245, 297, 317, 339), which is only valid while the tap sits on the main run loop (comment at line 296).

1. `heardEvent`, a main-actor `var`, is written on the first event (lines 245 to 250). It is read by the `access` property (line 52) to decide whether the 27.3 "Choose Apps" warning shows.
2. For a brightness press (`routeBrightnessPress`, lines 293 to 333): `explicitTargets()` (lines 297 and 373 to 385) reads `DisplayManagerAccessor.shared.displays` (line 374), `SettingsService.shared.brightnessKeyTarget` (line 375), `SettingsService.shared.brightnessKeySelectedDisplayUUIDs` (line 379) and each display's `displayUUID` (line 380). Whether it is non-nil decides the consume at lines 298 to 304.
3. Still in `routeBrightnessPress`: `NSEvent.mouseLocation` (line 306), `NSScreen.screens` and each screen's `frame` (line 307), `screen.displayIDIfKnown` (line 308), then `DisplayManagerAccessor.shared.displays` matched by `displayID` (line 318) and `display.isBuiltin` (line 320). That decides the consume at lines 322 to 332.
4. For a volume or mute press (`routeVolumePress`, lines 337 to 369): `VolumeService.shared.volumeKeyTargets(in: DisplayManagerAccessor.shared.displays)` (lines 339 to 341), whose consume decision is `targets.first` being non-nil (line 342). Inside it (VolumeService.swift lines 146 to 176) it reads each display's `isBuiltin`, `volumeSupported`, `name` and `displayUUID`, the CoreAudio default output device, its transport type, device UID, name and whether it has a system volume control, the display UUID cache keyed by audio device UID, and `SettingsService.shared.volumeKeyTarget` and `volumeKeySelectedDisplayUUIDs` (lines 173 and 174). The CoreAudio reads are system calls, so they are the costliest part to keep in the callback.
5. State the callback reads that is not main-actor: `event.flags` (lines 294 and 345), the key code and the media key `data1` from the event itself (lines 255, 275 to 277), and the `nonisolated` constants (lines 59 to 69). These need no snapshot.
6. The disabled-event branch (lines 231 to 242) touches `disabledAt`, `stop()` and `retryUntilArmed()` only inside `DispatchQueue.main.async`, so it already hands off correctly. `stop()` would need to stop the tap thread's run loop (see below).

What the snapshot must hold: the display list reduced to display id, UUID, built-in flag, `volumeSupported`, name, global bounds in Core Graphics coordinates and a per-display "controllable" flag; the brightness target and its selected UUID set; the volume target and its selected UUID set; and the result of the volume routing decision, or the audio facts it needs (the default output's display UUID or name, whether it is display audio, whether it has a system volume). The brightness decision after the snapshot is: explicit targets non-empty, so consume; otherwise the display under the pointer is a controllable external, so consume; otherwise pass through.

Lifecycle notes for the tap thread (Inference): create the tap on the main thread as now, so the permission result and the retry loop stay where they are; add the run loop source on the tap thread, and enable and disable the tap there, as MediaKeyTap does with `CFRunLoopPerformBlock` on its loop (source 11). `stop()` must remove the source, stop the run loop (`CFRunLoopStop`) and let the thread finish before `selfRetained` is released (line 135), because the C callback holds the unretained context pointer.

## What I could not confirm

The callback timeout in seconds: no Apple page, header or forum answer gives it.

Any Apple statement on thread QoS or priority for a tap thread, or any recommendation of a dedicated thread. The only evidence is the "run loop defines the thread" statement and AltTab's `.userInteractive` choice.

How skhd, Karabiner-Elements and Rectangle service their taps. The skhd and Karabiner fetches did not return the tap setup, and Rectangle was not read. Karabiner-Elements is also known to use IOHID rather than a session tap, which I did not verify.

Whether `NSEvent.mouseLocation`, `NSScreen.screens` and `NSScreen.displayIDIfKnown` are safe off the main thread, and whether a system-defined media key event carries a usable `location`.

Behavior of a tap and its thread across sleep and wake, fast user switching and Secure Event Input.

Whether the revoke hang (threads 844416 and 735204) happens with the tap on a background run loop, and whether it is fixed on 27.3. Nothing in the sources says.

What the final macOS 27.3 permission model is: the one DTS thread (857997) was written during the betas and says the area was still changing.

The `os_unfair_lock` priority-inversion behavior for this case (Apple's page does not describe it).

## Sources

1. https://developer.apple.com/documentation/coregraphics/cgevent/tapcreate(tap:place:options:eventsofinterest:callback:userinfo:).md
2. `CGEvent.h` in `/Library/Developer/CommandLineTools/SDKs/MacOSX27.2.sdk/System/Library/Frameworks/CoreGraphics.framework/Versions/A/Headers/`
3. https://developer.apple.com/documentation/coregraphics/cgeventtype/tapdisabledbytimeout.md
4. https://developer.apple.com/documentation/coregraphics/cgeventtapcallback.md
5. https://developer.apple.com/forums/thread/857997
6. https://developer.apple.com/forums/thread/744440
7. https://developer.apple.com/forums/thread/735204
8. https://developer.apple.com/forums/thread/844416
9. https://developer.apple.com/documentation/os/osallocatedunfairlock.md
10. https://developer.apple.com/documentation/synchronization/mutex.md
11. https://raw.githubusercontent.com/MonitorControl/MediaKeyTap/master/MediaKeyTap/MediaKeyTapInternals.swift
12. https://raw.githubusercontent.com/lwouis/alt-tab-macos/master/src/util/BackgroundWork.swift and https://raw.githubusercontent.com/lwouis/alt-tab-macos/master/src/events/KeyboardEvents.swift
13. https://docs.rs/crate/keytap/0.3.0/source/src/platform/macos/tap.rs
14. https://raw.githubusercontent.com/Hammerspoon/hammerspoon/master/extensions/eventtap/libeventtap.m
15. https://lists.apple.com/archives/accessibility-dev/2011/Mar/msg00014.html
