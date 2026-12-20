# Returning memory after MonitorPanel rebuilds its mode lists

Date: 2026-12-15. Applies to Crisp (Swift 6, deployment target macOS 14, runs on 14, 15, 26 and 27; measured on macOS 27.3, Apple Silicon). Check it again after 2027-06-15. Labels: "Source" means a cited document or source file, "Test" means a run on this Mac on 2026-12-15, "Inference" means my reading, not stated by a source.

## Recommendation

Do not call `malloc_zone_pressure_relief` on Crisp's own schedule. It is public API, but it is documented as a way to tell malloc that the process is under memory pressure, and the system already does that: libdispatch registers a memory pressure source in every process and calls `malloc_memory_event_handler`, which calls `malloc_zone_pressure_relief(0, 0)`. On macOS 27 Apple Silicon the default allocator is xzone malloc, whose pressure relief hook does nothing, and a test on this Mac showed the call returning 0 bytes and changing nothing. So the call would be a timer that does no work on the Macs we care most about.

Free memory on Apple Silicon already goes back to the kernel without any call. xzone malloc queues freed chunks in a deferred reclaim ring, the kernel drains it by its own rules, and `footprint` does not count reclaimable memory. What stays in the footprint is memory that is still in use, or pinned by live objects on the same pages (fragmentation). No malloc call can return those pages.

Treat the 125 MB plateau as a measurement problem first, then a cause problem. First prove that the extra memory is freed-but-retained and not live or fragmented (see Measurement). If it is live or fragmented, the intended fix is at the cause: reduce how often and how long the large MPDisplayMgr object graph exists, because Apple's guidance is to hold memory for a shorter time and to allocate when needed. Whether releasing the manager stops the three background rebuilds is an inference that must be measured before any code changes. If the plateau is stable and under pressure the system reclaims what it can, then about 125 MB for this app is acceptable and no code change is needed.

## 1. What footprint counts

Source: WWDC 2018 session 416 says the footprint is the dirty and the compressed segments, and clean memory does not count. WWDC 2021 session 10180 repeats it as "Memory footprint = Dirty memory + Compressed Memory". It defines dirty memory as memory written by the app, including all heap allocations from malloc.

Source: the macOS `footprint` man page says a process's footprint equals all its Dirty memory, which includes the compressed ("Swapped") part. It defines Reclaimable as resident memory explicitly marked as available for reuse, for example with `madvise(MADV_FREE)`, and says the system may take it back at any time under pressure. Dirty is defined as memory that is "neither backed by a file nor marked reclaimable". So reclaimable pages are not in the footprint.

Source: WWDC 2018 session 416 says the swap (compressed) size shown in tools is the precompressed size, not what the data compressed down to. Inference: the vmmap figure of 97 MB dirty with about 47 MB compressed overstates the real cost of the compressed part, so it should not be compared directly with the 57 MB that `heap` reports as live.

Source: the same session says that freeing memory is complicated by the compressor, because touching compressed pages can use more memory than before. Apple's advice there is policy changes (cache less, throttle background work), not forcing pages back.

Answer to question 1: yes, phys_footprint counts dirty pages that malloc keeps after free, and it counts compressed pages. It does not count pages that malloc has marked reclaimable. Apple names footprint as the metric to care about (dirty plus compressed). The 2018 and 2021 sessions are about iOS, but the 2018 session says most of it applies to other platforms. They do not say how macOS differs.

## 2. Does libmalloc give memory back by itself

All of this is from the libmalloc source at github.com/apple-oss-distributions/libmalloc, main branch, commit dated 2026-04-17. I could not verify which macOS release that commit matches, so the claims about macOS 14, 15 and 26 below are from the source's platform switches, not from running those systems.

xzone malloc is the default on arm64. `_malloc_should_enable_xzone` in `src/malloc_config.c` returns false for 32-bit, for Intel (including Rosetta), for bridgeOS, for a short list of named processes and for some tvOS cases. For everything else the last line is `*reason_out = "default"; return true;`. `src/malloc.c` then creates `xzm_main_malloc_zone_create` and names it "DefaultMallocZone", so the zone name in `heap` and `vmmap` does not tell the two allocators apart. Inference: Crisp on Apple Silicon on the macOS version this commit belongs to uses xzone malloc. I did not confirm the allocator in a running Crisp. The `vmmap` category "Malloc Small (empty)" and the "Reclaimable" column in `footprint` fit xzone, but they are not proof. Test, later the same evening: `footprint -p` on the running Crisp lists a "Deferred Reclaim" category (one region), which is the xzone reclaim ring, so Crisp does run xzone. Its footprint also fell from 125 MB at 22:10 to 92 MB at 22:13 with no call and no user action, after two resolution changes had taken it to 138 MB. That is the deferred reclaim draining by the kernel's own rules.

xzone frees through deferred reclaim. `doc/xzone_malloc.md` ("Deferred reclaim") says the kernel monitors process-local and system-wide memory conditions to decide whether and when to drain a shared ring buffer, and that the allocator reports freed pages to it as eagerly as possible. `src/platform.h` sets `CONFIG_XZM_DEFERRED_RECLAIM 1` for `TARGET_OS_OSX`. In xzone, `src/xzone_malloc/xzone_malloc.c` batches freed chunks into the buffer (`xzm_reclaim_mark_free_locked`) and updates kernel accounting (`mach_vm_reclaim_update_kernel_accounting`).

The kernel side is in XNU (`osfmk/vm/vm_reclaim.c`, `vmdr_calculate_autotrim_threshold`). It drains the buffer on its own when the reclaimable bytes that stayed unused over its sampling window reach a share of the task's lifetime-peak phys_footprint: 10 percent at normal pressure, 5 percent at warning and urgent, 1 percent at critical (tunables `vm_reclaim_autotrim_pct_normal`, `_pressure`, `_critical`; sampling period 10 s). Source for this XNU file: github.com/apple-oss-distributions/xnu, commit dated 2025-10-16, so a version I cannot match exactly to macOS 27.3. Inference: with a 138 MB peak, up to about 14 MB of free memory may sit in the ring at normal pressure by design. That is far below 40 MB.

The old magazine allocator (Intel, Rosetta, and processes where xzone is off) does not madvise every free by default: `DEFAULT_AGGRESSIVE_MADVISE_ENABLED` is false on macOS in `src/platform.h`. It madvises when a region moves to the depot (`small_free_scan_madvise_free` in `src/magazine_small.c`) and on pressure relief (`small_madvise_pressure_relief`). There the pressure call can matter. That does not apply to Apple Silicon Macs with xzone on.

Memory pressure response. `_dispatch_memorypressure_init` and `_dispatch_memorypressure_create` in libdispatch `src/event/event_kevent.c` create a `DISPATCH_SOURCE_TYPE_MEMORYPRESSURE` source in every process that uses the dispatch event loop, with the mask `malloc_memorypressure_mask_default_4libdispatch`. The handler `_dispatch_memorypressure_handler` ends with `malloc_memory_event_handler(memorypressure)`. In `src/malloc.c`, `malloc_memory_event_handler` calls `malloc_zone_pressure_relief(0, 0)` when the event is in `MALLOC_MEMORYSTATUS_MASK_PRESSURE_RELIEF`, which is `NOTE_MEMORYSTATUS_PRESSURE_WARN | NOTE_MEMORYSTATUS_PRESSURE_NORMAL` on macOS (`src/internal.h`). Note that normal as well as warning events trigger it. The comment in `src/internal.h` says this is by design: "libdispatch will register eligible processes for memory-pressure notifications ... will then call into malloc to return unused memory".

## 3. malloc_zone_pressure_relief

Source: `include/malloc/malloc.h` declares `size_t malloc_zone_pressure_relief(malloc_zone_t *zone, size_t goal)` with availability from macOS 10.7. The comment says it "advises the malloc subsystem that the process is under memory pressure" and that malloc should make its best effort to release (munmap) `goal` bytes. Goal 0 means maximal relief, a NULL zone means all zones, and the return value is the bytes released. It is in the public header. I found no Apple documentation page or man page for it.

Source: in xzone, `src/xzone_malloc/xzone_malloc.c` sets `.pressure_relief = malloc_zone_pressure_relief_fallback`, and `malloc_zone_pressure_relief_fallback` in `src/malloc_common.c` is `return 0;`. The magazine allocator and the nano allocator do implement it (`szone_pressure_relief` in `src/magazine_malloc.c`, `nanov2_pressure_relief` in `src/nanov2_malloc.c`).

Test (2026-12-15, macOS 27.3, arm64, a small C program in the scratchpad): allocate 50,000 blocks of 2 to 5 KB, free all, wait 15 s, call `malloc_zone_pressure_relief(NULL, 0)`. Footprint fell from 184.5 MB to 15.0 MB at the free, with no call, and stayed 15.0 MB after the call, which returned 0 bytes. Second run, freeing 9 of 10 blocks and keeping every tenth: footprint stayed at 136.8 MB, and the call again returned 0 and changed nothing. Third run, the same program built for x86_64 under Rosetta (magazine allocator): the call also returned 0 and changed nothing. This does not show the whole behavior of the magazine allocator, because Rosetta may not mirror a native Intel run. It does show that on this Mac the call has no effect, and that live objects scattered over pages keep memory resident, which no allocator call changes.

Who calls it, by source. libdispatch calls it through `malloc_memory_event_handler` on system pressure events, as shown above. WebKit's `MemoryPressureHandlerCocoa.mm` (`Source/WTF/wtf/cocoa/`) installs a `DISPATCH_SOURCE_TYPE_MEMORYPRESSURE` source with its own response logic, and calls `malloc_zone_pressure_relief(nullptr, 0)` and `WTF::releaseFastMallocFreeMemory()` only in the handler for its simulated `org.WebKit.lowMemory` notification. Its real-pressure path goes through `respondToMemoryPressure` and `releaseMemory`, whose body is in another file I did not read. I could not verify how Chromium uses it. A search found only that Chromium's Mac monitor reads `kern.memorystatus_vm_pressure_level`.

Answer to question 3: it is public, and advisory, and meant to be called when the process is under pressure. Calling it on a timer after a display change is not the documented intent. Inference: it is a shortcut, and on xzone it is also useless.

## 4. Apple's intended response to memory pressure

Source: WWDC 2018 session 416 says that on a memory warning an app should change policy, such as not caching for a while or throttling background work, and warns that emptying a cache can use more memory because the cache pages are touched and decompressed. It recommends NSCache because it is purgeable, which "works even better in a memory-constrained environment". The session also says the app is not always the cause of a memory warning.

Source: the libdispatch memory pressure source (`DispatchSource.makeMemoryPressureSource(eventMask:queue:)`, events warning, critical, normal) is the public hook for app-level response. I did not fetch the Apple documentation page for it (it needs JavaScript), so the exact documented text is not quoted here. Inference from the sources above: an app should use that source only to drop its own caches or rebuildable objects, and should leave returning free pages to malloc and the kernel.

For Crisp that means: the pressure source could release the MPDisplayMgr and its derived lists when the system is under warning or critical pressure, and rebuild when next needed. That is an inference, not Apple text, and it costs the 0.6 s rebuild on the main thread.

## 5. The root cause: a private object that rebuilds its lists

Facts from the task: MPDisplayMgr rebuilds every display's mode list three times on a resolution change, about 0.5 s each, and Crisp does not ask for it. No Apple source describes MonitorPanel, it is private, so every statement here is inference.

Option A, keep the one long-lived manager (today). Needs no new code. Cost: the rebuild churn continues, and memory depends on the allocator and the fragmentation the churn leaves behind.

Option B, create it on demand inside an `autoreleasepool` and release it. This matches Apple's general guidance (WWDC 2021 session 10180: hold memory for a shorter time, wait to allocate memory until needed, and WWDC 2018: heap growth you cannot return is the real cost). The earlier fix in commit 6110c05 already used a pool for the same reason. Inference: if the framework listens for display reconfiguration only while the manager object lives, a released manager stops the three rebuilds, and the memory they touch is not produced at all. This is the part to measure. The cost is that HDR state is read during SwiftUI renders, and a 0.6 s build cannot sit in a render, so Option B needs a cheap cached read, or a short-lived manager built off the render path when the panel opens or a preset applies. That is a design change, not a one-line fix.

Option C, public API instead. I verified nothing here. Inference: public CoreGraphics gives mode lists (`CGDisplayCopyAllDisplayModes`) and the current mode, and `NSScreen` gives EDR headroom values (`maximumExtendedDynamicRangeColorComponentValue` and the potential value), which show the current effect of HDR, not the user's HDR preference, and I know of no public setter for that preference. Presets and color modes are likely the same. So Option C would probably not cover the toggle and the presets. This must be checked in the SDK headers before ruling it in or out.

## 6. Is about 125 MB a problem

Test, 2026-12-15 22:20 to 22:27: 14 resolution changes, 4 to 5 s apart, took the footprint from 92 MB to 134 MB with the first two changes, and the other 12 added nothing (peak stayed 138 MB). It was 90 MB about 80 s after the last change and stayed there for 5 minutes. So it does not grow with repeated changes, and no code change is needed. Footprint readings above 1.8 GB seen during these tests came while vmmap, heap or a second `footprint` ran on Crisp, and are false.

Source: WWDC 2018 and 2021 say memory is finite and shared, the app should only use what it needs, and a footprint limit with an EXC_RESOURCE exception exists on iOS. The sessions do not give a size target for a macOS menu bar app, and the only number they give is "about 25% fragmentation or less" as a rule of thumb for heap fragmentation. Apple gives no number for a macOS app.

Inference: 125 MB is not a failure by any Apple rule I found, and by the xzone design some of it is expected. It is still about double the 58 MB at launch, and the earlier 288 MB peak, which was not reproduced, is the number that would worry me. The open question is whether the footprint is bounded.

Measured contradiction check. The task says about 40 MB is freed memory that malloc keeps. The sources point the other way for Apple Silicon: freed memory is reclaimable and is not in the footprint, and in my test the unpinned free memory dropped out of the footprint at once. So the 40 MB gap between `heap` (57 MB live) and vmmap (97 MB dirty) is more likely fragmentation and precompressed size than freed pages held back. `heap` on the Crisp that was running during this research printed a zone fragmentation of 24 percent (14.6 MB frag of a 153.5 MB zone), and `footprint` showed 3.9 MB Reclaimable. That is one process at one moment and a different state, so it is a hint, not a result.

## Measurement that decides

Run on the same Mac and the same release build, with `footprint -p` and `vmmap -summary` (Malloc Small, Reclaimable, Swapped) and `heap` (zone allocated and FRAG columns), after settling 60 s:

1. At launch, and after 5, 10 and 20 resolution changes. If the footprint plateaus, the growth is bounded and no action is justified. If it grows with each change, the cause matters.
2. At each point, the Reclaimable column of `footprint`. If Reclaimable is large, freed memory is going back and the number to read is the footprint without it. If it is near zero while the footprint stays high, the memory is live or fragmented, not freed.
3. Compare heap "allocated" against dirty. If allocated is close to dirty minus fragmentation, nothing is retained.
4. Confirm xzone in the running Crisp. One way is to compare `heap` and `vmmap` output against the same test program, or to run `malloc_zone_pressure_relief(NULL, 0)` from a debugger attached to Crisp and check that it returns 0. I did not do this.
5. Repeat with Option B in a dev build (manager released when the panel closes or built per use), same steps. Decide only if the plateau or the peak is clearly lower, and only then weigh the 0.6 s rebuild cost.

Do not add a pressure-relief timer without first showing that its return value is above 0 in Crisp. On this Mac in my test it was 0.

## What I could not verify

The running Crisp uses xzone (the "Deferred Reclaim" region, see section 2). I could not map the libmalloc and XNU commits (2026-04-17 and 2025-10-16) to macOS 27.3, or to 14, 15 and 26. I did not read the Apple documentation page for `DispatchSource.MemoryPressureEvent` or `NSCache`. I did not verify Chromium's use of the call, nor the full WebKit pressure path. I did not test the claim that releasing MPDisplayMgr stops the background rebuilds, and I did not check the SDK headers for a public HDR preference setter.

## Sources

- WWDC 2018, session 416, iOS Memory Deep Dive: https://developer.apple.com/videos/play/wwdc2018/416/
- WWDC 2021, session 10180, Detect and diagnose memory issues: https://developer.apple.com/videos/play/wwdc2021/10180/
- `man footprint` on macOS 27.3 (columns Dirty, Swapped, Reclaimable)
- libmalloc (apple-oss-distributions), main, commit dated 2026-04-17: https://github.com/apple-oss-distributions/libmalloc. Files and functions: `include/malloc/malloc.h` (`malloc_zone_pressure_relief`), `src/malloc.c` (`malloc_memory_event_handler`, `malloc_zone_pressure_relief`, `xzm_main_malloc_zone_create` use), `src/malloc_config.c` (`_malloc_should_enable_xzone`), `src/platform.h` (`CONFIG_XZM_DEFERRED_RECLAIM`, `DEFAULT_AGGRESSIVE_MADVISE_ENABLED`, `CONFIG_MADVISE_PRESSURE_RELIEF`), `src/internal.h` (`MALLOC_MEMORYSTATUS_MASK_PRESSURE_RELIEF`, the comment on libdispatch), `src/malloc_common.c` (`malloc_zone_pressure_relief_fallback`), `src/xzone_malloc/xzone_malloc.c` (`.pressure_relief`, `xzm_reclaim_mark_free_locked`), `src/magazine_malloc.c` (`szone_pressure_relief`), `src/magazine_small.c` (`small_madvise_pressure_relief`, `small_free_scan_madvise_free`), `doc/xzone_malloc.md` (Deferred reclaim)
- libdispatch (apple-oss-distributions), commit dated 2025-10-16: https://github.com/apple-oss-distributions/libdispatch, `src/event/event_kevent.c` (`_dispatch_memorypressure_init`, `_dispatch_memorypressure_create`, `_dispatch_memorypressure_handler`)
- XNU (apple-oss-distributions), commit dated 2025-10-16: https://github.com/apple-oss-distributions/xnu, `osfmk/vm/vm_reclaim.c` (`vmdr_calculate_autotrim_threshold`, tunables `vm_reclaim_autotrim_pct_*`)
- WebKit: https://github.com/WebKit/WebKit/blob/main/Source/WTF/wtf/cocoa/MemoryPressureHandlerCocoa.mm and `Source/WTF/wtf/MemoryPressureHandler.cpp`
- Chromium Mac memory pressure monitor (not read in full): https://chromium.googlesource.com/chromium/src/+/main/base/process/memory_mac.mm
- Local test program and results: scratchpad `mt.c`, run 2026-12-15 on macOS 27.3 (arm64 and x86_64 under Rosetta)
