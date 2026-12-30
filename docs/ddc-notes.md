# DDC/CI field notes

Findings from a 2026-08 debugging session with two externals on an M4 Max
(each on its own passive DP 1.4 to USB-C cable), plus the defenses Crisp
ships as a result. Read this before touching DDCService or chasing a
"brightness slider does nothing" report.

## The stack

- `Crisp/Services/DDCService.swift`: raw DDC/CI. On Apple Silicon this is
  IOAVService I2C against DCPAVServiceProxy registry nodes, paired to
  displays by CoreDisplay/IORegistry location first, then
  vendor/product/serial identity, then traversal order. Every operation
  runs on that display's own serial queue: one channel that blocks for
  seconds (#72) can no longer hold up the other monitors. Validates every
  reply's header AND checksum. Quarantines a display's reads after 6
  consecutive failed reads of one value, each of up to 3 attempts (10 min expiry, fresh
  probe window after; see "Reads right after a wake"). The
  whole display-to-channel map is flushed on any display reconfiguration
  (IDs get reshuffled with no removal event).
- `Crisp/Services/BrightnessService.swift`: routing and pacing. DDC when
  it works, full-range software gamma when `ddcAvailable` latches false (3
  consecutive failed writes), and full-range software gamma while a
  display is in HDR mode (`hdrDimmedDisplays`, pushed by
  BrightnessBoostService): a DisplayHDR monitor owns its luminance and
  silently discards DDC brightness writes while still acking them. Writes
  coalesce per display (latest target wins, ~50 ms floor) and carry a
  topology/request token, so a reply that lands after a reconnect or after
  a newer drag value is discarded instead of applied. While a write is
  outstanding and DDC capability is still unknown, the gamma preview shows
  the target immediately and settles once the hardware acks.
- The unified log, subsystem `com.crisp.app`, categories `ddc`,
  `brightness`, `volume`, `keys`. Channel pairing per display and the
  strategy it took, every probe reply or its failure class (I2C error,
  bad header with the first six bytes, bad checksum, max 0), writes that
  failed all three attempts, the three-failure latch to gamma, HDR
  routing, read quarantine start and expiry, the map flush on
  reconfiguration, any single I2C op over 500 ms (issue #72 saw 12 s reads),
  and the key tap lifecycle. Per-write chatter sits at debug (memory only). The bug form
  asks reporters for `log show --last 30m --predicate 'subsystem ==
  "com.crisp.app"' --style compact`. Read that capture before asking
  questions; #14, #57 and #72 were each one capture's worth.
- `scripts/ddc-probe.swift`: read-only. Lists displays, channels, and
  raw VCP 0x10 replies with header/checksum verdicts. Run this FIRST when
  a slider goes dead; it names the failure in seconds.
- In-app tell for a user's Mac (no scripts): `defaults write com.crisp.app
  crisp.showBrightnessControlMode -bool true`, relaunch Crisp. A caption
  above each brightness slider then reads DDC (green, a write or read
  succeeded), Software (orange, the three-failure latch flipped to gamma,
  or Software chosen in the Brightness Control row), or System for the
  built-in; nothing until the first write settles it.
  `-bool false` or `defaults delete` puts it back. Not in 1.5.0.
- `scripts/ddc-write-probe.swift [aoc|dell] <value ... | burst>`: sends
  real brightness writes (visible on the monitor). `burst` simulates a
  slider drag (61 writes, 50ms pacing).
- `scripts/ddc-stress-probe.swift`: interleaves garbage-channel reads
  with healthy-channel writes/reads, for cross-contamination testing.

## Message shape (Apple Silicon)

Crisp sends each DDC/CI message twice, with 10 ms before each copy, waits 50 ms for a reply and reads 11 bytes. MonitorControl (`Arm64DDC.swift`), AppleSiliconDDC (BetterDisplay) and m1ddc (`DDC_ITERATIONS 2`, "depending on display this must be set higher") use the same defaults, all from one author. Until 2026-11 Crisp sent one copy, waited 40 ms and read 12 bytes.

Why: PR #245 (@janosmiko) measured an Alienware AW2725DF and AW3423DWF (DP through a Thunderbolt 4 dock, M3 Max) that act only on the second copy. A single Get VCP got only null replies (`6E 80 BE`) at any wait from 40 to 200 ms, and a single Set VCP changed nothing. With no gap before the copies, a 40 ms wait and a 12-byte read, doubled reads stopped their DDC (I2C error `0xE00002CA`) after 15 to 34 requests; with the shape above, 880 doubled reads stayed valid. Doubled Set VCP writes still stop their DDC after 8 to 151 writes at any pacing, and BetterDisplay's writes did the same within 300 brightness changes; only a dock replug brings it back. That is their firmware: Crisp has no model list for it, so on those monitors the brightness slider can take the DDC down, and input switching with it.

Cost on the U3419W (direct cable, 2026-11-02, Crisp quit, VCP 0x10 and 0x60): without retries, one copy gave 400 of 400 valid replies and two copies 385 of 400 (11 null replies, 4 replies missing their first byte, as if the second copy cut into the reply to the first). With Crisp's 3 attempts, 0 of 200 reads failed, 7 needed a second attempt, and a read took 95 ms instead of 53. Brightness sweeps 100 to 40 and back at 50 ms pacing gave no write errors and no visible flash with either shape.

The capabilities read keeps one copy: doubled chunk requests stopped the Alienwares' DDC at byte 208, and a failed capabilities read only falls back to the standard input list.

## HDMI converter address (#447)

Some Macs drive the built-in HDMI port through a DisplayPort to HDMI converter, the MCDP29xx (reported on the M1 and M2 Mac mini and the M1 Pro and M1 Max MacBook Pro). It takes DDC/CI at I2C address 0xB7. At 0x37 it acks writes and drops them, and every reply is a null frame (`6E 80 BE`), so the slider moves and the monitor does not. The channel's registry parent names the converter: `EPICProviderClass` is `AppleDCPMCDP29XX`. `DDCServiceMatcher.chipAddress` picks the address from that class. The data address 0x51, the checksums and the 50 ms reply wait stay the same (m1ddc needed 50 ms there too, 10 ms gave empty replies).

Sources: waydabber/m1ddc PR #60, tested on an M1 Mac mini, and MonitorControl issue #1942, where an M1 Pro MacBook Pro got a bad reply at 0x37 and correct reads and writes at 0xB7. Not measured by Crisp: no Mac here is known to have this converter.

Newer Macs use another converter, the PS190 (`AppleDCPPS190`): M2 Pro, M3 Pro and M5 MacBook Pro and the M4 Max Mac Studio, from the aurora-silicon/linux sources and vorssaint-utils issue #4493. It stays at 0x37: MonitorControl's writes work through it on the M5, and input writes at 0x37 over HDMI worked on the M4 Max MacBook Pro here (see Input switching), whose class is not read yet but is probably the same. `AppleDCPMCDP2900` and `AppleDCPPS186` also stay at 0x37, not measured. The `pairing:` log line and `scripts/ddc-probe.swift` print the class and the address.

## Measured monitor behavior

**AOC Q27G3XMN** (DP, 165Hz): reads are unreliable by design defect.
Publicly documented (blog.szynalski.com/2024/06/aoc-q27g3xmn-review):
roughly half of all DDC commands are randomly ignored, across batches,
with no firmware update path. Observed reply garbage: DDC NULL frames
(`6E 80 ...`), echoes of our own request, repeated single-byte noise,
stale EDID bytes. Reads degrade further under read traffic (clean first
read after power-on, garbage within a few) and occasionally recover.
Writes are reliable except when the controller fully wedges. Treat this
monitor as write-only; that is what the quarantine effectively does.

**Dell U2412M** (DP, portrait): textbook-clean DDC in both directions,
absent from every quirk database. Two quirks anyway: (1) incoming DDC
writes auto-dismiss its OSD menu; (2) app brightness traffic while its
OSD menu is open can wedge its DDC controller completely deaf (no I2C
ack at all): this is what BetterDisplay's "does not support DDC" panel
was showing. Also: it applies each brightness write with an internal
fade, so rapid write streams (long slider drags) visibly flash as each
write restarts the fade. Seen on other Dells too; accepted as a quirk.

## Reads right after a wake

Measured 2026-12-22 on the AOC Q27G3XMN with Crisp quit: one Get VCP 0x10 in Crisp's wire shape every 100 ms across two display sleeps (20 s and 75 s). The I2C calls return success the whole time; only the bytes change.

- From about 12 s into the sleep every reply is eleven `00` bytes: the monitor is in standby, still listed online.
- At the wake macOS lists the display as active at once, on the old connection. For about 2.2 s the replies are runs of one byte (`01`, `95`, `00`). In 38 hours of Crisp's own log, a `01 01 01 01 01 01` header came only in the first second after a channel map flush (18 of 18), never later.
- Then the read fails with `0xE00002C0`, the channel and the display are gone for about 1 s, and the display comes back. From the first read after that, replies are valid, ten and more in a row.

So a monitor is not readable for a time after a wake, about 3 s here, more than 5 s on two Dell S2725QS (PR #436), and nothing signals the end of it. When the display comes back through a reconfiguration, the flush clears the quarantine and the fresh reads work (128 of 132 arrivals in that log gave a good read within 0.6 s). When no reconfiguration follows, the failures stay counted.

Until 2026-12 each of a read's three attempts, 50 ms apart, counted as a failure, and brightness, volume and input share the counter. Two reads in that window reached the limit of six within a second, reads stopped for 600 s, and the re-read 3 s after a refresh, which exists for a monitor that answers late, returned nothing. Now a read counts once, whatever number of attempts it made, and each value (brightness, volume, input) has its own count, cleared by a good read of any of them. One arrival sends 3 reads to a monitor with all three and 2 more at the 3 s re-read, so a shared count of reads would leave such a monitor one failed read from the quarantine after a slow wake, while a monitor with brightness only would get six rounds. With reads forced to fail for 2 s after a flush, the old count quarantined at 0.8 s and the 3 s re-read got nothing; the new count has no quarantine and the 3 s re-read returns the level. With all three values read and failures forced for 6 s, 7 reads failed with no quarantine and the next read was good. With every read forced to fail, the quarantine starts at the sixth failed read of one value. A read to a display with no DDC channel (a virtual display) is not sent and not counted; 29 of 36 quarantines in that log were such displays. No delay after a wake is added: the time differs per monitor, and a read at the next panel open covers one that needs longer.

The probe's 1,738 requests in three minutes did not make this monitor worse: the share of valid replies stayed between 55% and 71% from start to end.

When both reads at an arrival fail (seen on a real plug-in on 2026-12-22: junk replies were still coming 3.3 s after the arrival), Crisp shows the level it saved for that monitor, for brightness and for volume, until the next panel open reads it. Volume had no saved level before that date: it started at 0, the panel open read only monitors that had never answered, and a Volume Up press wrote 6 to a monitor that was at 29. Now the level and the monitor's volume maximum are saved per monitor, a new display starts from them, and the panel open also reads the volume of a monitor whose last volume read failed.

## AVService pairing (Apple Silicon)

The DDC channel (DCPAVServiceProxy) and a display's identity (DisplayAttributes ->
ProductAttributes) live in sibling subtrees under the same dispextN registry node;
identity is never an ancestor of the AVService, so an upward parent-chain walk can't
find it. `buildAVServiceMapByProximity` (DDCService.swift) does a single depth-first
walk of the whole IOService plane instead, associating each AVService with the most
recently seen identity (the same proximity strategy MonitorControl uses). Matching
order: (1) stable CoreDisplay/IORegistry location, (2) vendor+product+non-zero serial
then vendor+product, (3) traversal-order fallback for anything identity matching
missed (e.g. two identical monitors that share vendor/product/serial). An earlier,
ancestor-walk-based approach fell through to a sorted-CGDirectDisplayID index whenever
the walk failed, which mis-paired channels and drove the wrong monitor; the sorted
index doesn't track that the AVService order follows the framebuffer order within the
same subtree, which is what proximity matching relies on instead.

## Volume keys and the audio output (#276)

Measured on 2× LG HDR 4K over DisplayPort, MacBook Pro M1 Max with the lid closed,
macOS 26.6.2.

macOS names identical displays `LG HDR 4K (1)` and `LG HDR 4K (2)`, while CoreAudio names
both of their audio devices plain `LG HDR 4K`. The device UIDs carry vendor and product
only (the second gets an extra `_xxxxxxxx` suffix), no serial, so neither the name nor
the UID says which monitor is playing.

The IORegistry does. Under each `dispextN`, next to the framebuffer (`AppleCLCD2`, whose
path CoreDisplay reports as the display's location) and the DDC channel, a
`DCPAVAudioDriver(iop-dcpextN-nub)` carries a `"device UID"` property equal to the
CoreAudio UID. `VolumeService` finds the driver with the default output's UID and takes
the display on the same `dispextN`; on the LGs that is the monitor actually playing.
`"device UID"` is undocumented, so without it the names decide: an exact match, then a
match without macOS's ` (n)` suffix (every such display steps, only one is audible),
then the lone HDMI/DisplayPort candidate.

`kAudioHardwareServiceDeviceProperty_VirtualMainVolume` is not settable on either LG
output and is settable on the MacBook speakers. A Volume Keys selection only takes the
keys when it isn't, so outputs macOS controls itself keep them.

## TV volume over HDMI-CEC (#371, #416)

A TV with no DDC volume takes remote control key presses over HDMI-CEC. On Apple Silicon the CEC line is reached through the DisplayPort AUX tunnel: `IODPDeviceReadDPCD` and `IODPDeviceWriteDPCD` on the display's `DCPDPDeviceProxy`, registers 0x3000 (capability), 0x3001 (control), 0x300e (logical address mask), 0x3002 and 0x3010 (receive info and buffer), 0x3003 and 0x3020 (transmit info and buffer), 0x3004 (flags: 0x10 sent, 0x20 line error, 0x40 address not acknowledged, 0x80 data not acknowledged). Never IOCEC: `corercd` holds it, and failed attempts cleared macOS's logical address, which broke TV wake until `corercd` restarted (#371).

Measured by the PR's author with `scripts/cec-probe.swift` on a Mac18,5, macOS 27.3, one TV and one plain HDMI monitor on the same HDMI port (2026-12-24 and 2026-12-25):

- The registers do not tell a TV from a monitor. Both showed 0x3000 = 07, 0x3001 = 01, mask `10 80` (macOS holds playback address 4), and the same `IOCECService` node on the display's controller. The TV in standby read the same as the TV on.
- The receive buffer is no proof either: with the monitor connected it still held the TV's last frame from before the cable swap.
- A frame to address 0 ended with the sent flag (0x3004 = 10) on the TV, after 111 and 132 ms, and with the send bit cleared and no flag at all on the monitor, after 70 and 71 ms. No error flag came, though the DisplayPort spec and Linux `drm_dp_cec.c` expect 0x40 for a frame nobody acknowledges. `corercd` shares the flag register and can clear a flag before Crisp reads it.
- On the TV a Report Power Status frame was seen about 1.5 s after the Give Device Power Status question and a Report Audio Status frame 0.85 s after the Give Audio Status question, with the TV's own traffic in between. A reply to Crisp cannot be told from a reply to macOS, which uses the same address.
- A question frame is not a reliable detector. On 2026-12-28 the sent flag was missing in two of three tries on the TV, while `corercd` logged the TV's reply about 100 ms later each time; a reply to Crisp cannot be told from a reply to macOS, and an unchanged reply in the buffer does not show at all.
- macOS's own label does tell them apart (2026-12-28, same port): `MPDisplay.isTV` read true for the TV and false for the monitor. `hasTVModes` read false for both. The selector exists on macOS 14.8.7, 15.7.7, 26.6.2 and 27.3.

So Crisp sends no question at all. A display gets the CEC keys when its 0x62 read failed, macOS calls it a TV (`VolumeService.macOSCallsTV`, read through the shared `MPDisplayMgr` on the main actor, about 50 µs) and the tunnel and a playback address read as up (`CECVolume.init`, two DPCD reads). The label is checked first, so a plain monitor gets no AUX read. Nothing is saved: the checks run again when a display arrives, 3 s later, at each wake pass and at a panel open, so a TV whose tunnel comes up late gets its buttons at the next of those. The first frame on the wire is a key press, and the level and mute state are asked for 300 ms after a run of presses (`CECVolumeSession`), never before. An earlier design sent a Give Device Power Status frame to find a TV and kept each yes per display; it needed a wait for the reply, a rule for wakes and a saved list, and a ten-minute hold after two misses locked a real TV out (#416).

Run on a VM with fake registers and the label forced (2026-12-29): a display macOS does not call a TV got no register read and no frame at launch, 3 s later, two panel opens and a display sleep and wake; a TV got two register reads and no frame until a key press; a tunnel that was not ready gave no buttons, and they came at the next panel open once it was up.

Limits. The label is measured on one TV and one monitor on one Mac. A monitor that macOS calls a TV, sits on HDMI and has no DDC volume that answers gets buttons that do nothing, and so does a TV with CEC turned off in its own menu; Volume Control off for that display hides them. Such a monitor loses a write-only volume slider that was forced on (#57), because the buttons replace it while the tunnel is up. A TV that macOS does not call a TV gets no buttons. Not measured: a TV behind a USB-C adapter (Linux says many report the tunnel with the CEC pin not wired), a DisplayPort monitor (expected to stop at the tunnel bits), what the label rests on (the EDID is the likely source), and whether an AUX read or a key press during a display enable or disable does any harm (they do not go through `DDCService.hold()`).

## Failure classes and defenses

| Failure | Symptom | Defense |
| --- | --- | --- |
| Garbage reply passes weak validation | Bogus max poisons the write scale; slider saturates partway (100/255 = top 61% dead) | Checksum validation on every reply |
| Read-hammering a fragile controller | Controller degrades into garbage/wedge | Read quarantine, 6 failed reads in a row, 10 min expiry |
| Deaf channel (no ack) answers each read attempt after about 6 s | The arrival probe's 3 attempts per VCP code held a disconnect's DDC hold for 33 s (U2412M, 2026-10-05) | One failed attempt over 3 s quarantines reads at once; the capabilities read stops when reads are quarantined |
| Display IDs reshuffled, no removal event | Channel map crossed: each slider drives the OTHER monitor; both look dead | Full map flush on every reconfiguration, identity re-match, per-display generation token discards in-flight work for the IDs whose channel actually changed |
| One display's I2C blocks for seconds | Every other display's slider stalls with it | Per-display serial queues; coalesced latest-wins writes; immediate software preview while the write is outstanding |
| Channel goes deaf (no ack) | Writes fail cleanly; behind a frozen DP-to-HDMI dock each write attempt waits about 6 s, so 3 attempts per write before the latch kept the slider dead for about 54 s and every volume press waited 6 s (#167) | One write attempt over 3 s marks the channel deaf: later writes fail at once and reads are quarantined, so the 3-failure latch to full-range software gamma follows within about 6 s; cleared on reconnect and by Brightness Control: Hardware |
| Monitor in HDR discards DDC writes (still acks) | 15-100% of slider dead, ack-based detection blind | HDR state routes the whole 0-100 range to software gamma |
| Monitor acks brightness writes but never applies them (firmware; seen on a LEN Y27q-20 whose reads are all NULL frames) | Whole slider dead above the gamma-blend region, ack-based detection blind, reads give garbage so even max is unknowable | Software in the display's Brightness Control row sends the whole 0-100 range to software gamma (uuid-persisted, `crisp.brightnessForcedSoftware`) |
| Firmware fills the high byte of the volume max (Dell S2725DSM replies 0xFF64 for 0 to 100, #162) | Volume keys and slider give only mute or full volume | Volume max taken from the low byte (`DDCVolumeMax`), the byte ddcutil reads 0x62 from |
| A USB-C hub's HDMI path drops or blanks the display at a single DDC request (#346: an M4 Mac mini, two LG ULTRAGEAR; the fault followed the hub port, one Get VCP with no reply read was enough, and BetterDisplay's one request blanked it too) | The display unplugs and replugs dozens of times a minute from Crisp's launch reads, and the Mac stutters | Hardware Control (DDC) off on the display's page (`crisp.ddcOffDisplayUUIDs`): the channel lookup returns none and the async entries return at once, so nothing is sent, also at launch and reconnect; brightness goes to software and the Input, Volume Control and Brightness Control rows hide. A direct cable to the Mac avoids the hub |

## Recovery, in order of escalation

1. Open the monitor's OSD menu briefly (documented to wake a stale DDC
   handler; no power cycle needed).
2. Replug the video cable (forces re-enumeration; also clears every
   Crisp-side cache and latch via the reconfiguration path).
3. Pull the monitor's POWER cord ~10s (standby is not enough; the DDC
   controller stays powered). This is the only cure for a fully deaf
   controller, and per ddcutil's tracker even it is not guaranteed.

## The hold around enable and disable

WindowServer's display enable waits behind an in-flight I2C transaction on
the DCP, and the whole Mac freezes with it (2.8 to 3.0 s measured on a
wedged channel, #110). So every SkyLight enable and disable is wrapped in
`DDCService.hold()`: it drains the DDC queues, parks them until the
transaction has landed, and logs `waited N ms for DDC to go idle` past
500 ms. The 15 s safety timeout bounds only the parked phase. The drain
itself waits for whatever read or write is in flight with no Crisp-side
bound, on purpose: a read that takes 6 s to give up costs 6 s of waiting,
where issuing the transaction under it costs 6 s of a frozen Mac.

Probing a channel whose display is off or wedged holds the same DCP I2C engine for
about six seconds before it fails, so re-walking the registry for an unpaired display
on every DDC op kept that engine busy for most of a refresh, and WindowServer's enable
freezes behind it the same way (issue #33's shape; measured once as a 6 s freeze on a
reconnect that landed inside a 6 s volume read). `DDCService.noChannelSince` remembers
a miss for 20 s so a refresh does one walk instead of six, while still picking up a
monitor that answers late. A read attempt that fails after more than 3 s quarantines that display's reads at once for the same reason (`deafAttemptMs`): on 2026-10-05 a deaf U2412M's arrival probe queued 0x62 and 0x60 at 3 attempts each, every attempt took about 6 s, and the disconnect behind it waited 33 s. The reconfiguration flush still clears the quarantine, because a replug is recovery step 2 and IDs reshuffle, so a deaf channel costs one 6 s attempt per display change.

## Input switching (#196)

Measured on 2026-10-05 on the AOC Q27G3XMN, with the Mac on one input and a PC on another, through m1ddc (by display UUID, since its display numbers follow the main display) and crispctl.

An input write (VCP 0x60) from the Mac lands also when the Mac is not the active input: with the AOC showing the PC, a write from the Mac switched it back. Many monitors accept DDC only on the active input, so this is the AOC's behavior, not a rule; on such a monitor only the switch away works from Crisp.

While the monitor shows the other source, macOS keeps it online and active the whole time (30 samples over 15 s), so the pointer and new windows can go onto a screen nobody sees. That is the state that stopped `crispctl display poweroff`, which is why `InputSwitchService` disconnects the display after the write. The disconnect takes it out of the list within 0.6 s. A disconnected display has no DDC channel (the m1ddc write failed and its list dropped the AOC), so the way back is Reconnect first, then the write: the channel was back within 0.5 s of the Reconnect, and the AOC stayed on the PC until the write. That write makes the monitor re-link, and macOS loses the display for about 1.5 s before it comes back. So `InputSwitchService.reconnect` writes the Mac's input once, when the display is online, with no read back: with the Mac on HDMI and the PC on the DP input (USB-C), the write went out 190 ms after the enable and the AOC re-linked to the Mac about 0.5 s later. One test had the write acked with no switch, but there the Mac was on both inputs at once, so the other input was a second Mac display and not a real source. The case of the Mac on DisplayPort with a second computer is not measured: the AOC has one DP input.

A successful configuration commit can precede the monitor appearing in the online list. On an AW3425DW, the enable took 8.4 s and the channel appeared about 11 s later. For input returns, Crisp keeps the original port while waiting up to 15 more seconds for the same UUID, then submits one write. A timeout or failed write is reported as a failure. This does not shorten the WindowServer commit.

Keep Connected When Switching Inputs skips the disconnect for the selected display. It defaults to off. While away, reading the other computer’s input updates the selection without replacing the saved Mac port.

An input with no signal does not hold: the AOC switches to it and back at once, the same from its own OSD, so a test needs a live source on the target input.

Reads: over DisplayPort, 18 of 20 unvalidated 0x60 reads gave the right value, and Crisp's checksum check drops the other two; over HDMI none of the unvalidated reads were right. The AOC replies max 0x200E for 0x60, but other monitors report max 0 for a code with no scale, so reads of 0x60 accept max 0.

The capabilities string (365 bytes on the AOC, `60( 11 12 0F)` for HDMI 1, HDMI 2 and DisplayPort 1) read the same in two runs over DisplayPort, but about 9 of 10 chunk replies were bad: 93 and 192 requests for 13 good chunks. So `DDCService.readCapabilities` sends one chunk per queue turn (brightness keeps flowing between them) with a budget of 400 bad replies, and `InputSwitchService` reads it once per monitor, when its input list is first opened, and keeps the result.

## Rules of engagement

- Never trust an acked write as proof DDC works; only a checksum-valid
  read proves anything, and some monitors (AOC above) never give one.
- Never let a read result touch the write scale unless it validated.
- Avoid sending brightness from an app while a monitor's OSD menu is
  open when reproducing bugs; on some firmware that collision wedges the
  controller (undocumented anywhere else as of 2026-08).
- ddcutil (Linux) is the richest source of per-monitor DDC quirk
  knowledge: www.ddcutil.com/faq and its GitHub issues.
