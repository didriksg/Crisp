// swiftlint:disable line_length
/// The agent skill that `crispctl skill show` prints and `crispctl skill install` writes.
/// Compiled in, so every release carries the skill that matches its commands.
enum CrispControlSkill {
    static let text = #"""
    ---
    name: crispctl
    description: Control displays on a Mac that runs Crisp through its crispctl command line tool. Use when the user wants to read or set display brightness, switch Extra Brightness or HDR, list displays, disconnect and reconnect a display, switch a monitor's input, rotate a display, set its resolution and refresh rate, set a monitor's volume, change Image Adjustment (saturation, contrast, color temperature, gamma), list and apply saved presets, or create, change, remove and turn on and off Crisp's virtual displays from a script, a shortcut or an agent.
    ---

    # crispctl

    `crispctl` drives Crisp, a macOS menu bar app for external monitors, from the command line. It talks to the running app over a local socket, so Crisp must be running for the same user; crispctl never launches it.

    ## Find the tool

    This skill comes from `crispctl skill install claude` (or `codex`), which writes the copy that matches the installed crispctl; run it again after updating Crisp. Run `crispctl version`. If the shell cannot find it, use the copy inside the app: `/Applications/Crisp.app/Contents/MacOS/crispctl`. The Homebrew cask and the Command Line Tool switch in Crisp's Advanced Settings both link it into `/usr/local/bin`. If the reply is exit code 1 ("Crisp unreachable"), ask the user to open Crisp; do not start it yourself unless they ask.

    ## Start here

    1. Run `crispctl help` once. It is the reference for the installed version, and `crispctl <command> --help` gives the detail for one command. Trust it over this file where they differ.
    2. Run `crispctl display list --json` and pick displays by `uuid`. Runtime ids change after an unplug or a wake; uuids do not.

    ## The contract

    Always add `--json`. Without it crispctl prints text for people, which can change between releases. With it, every call prints one JSON object: `{"ok":true,...}` or `{"ok":false,"error":"..."}`. Exit codes: 0 ok, 1 Crisp unreachable, 2 bad arguments, 3 Crisp refused (this includes "display not found"). For exit 1 and 2 the object is on stderr, and stdout is empty.

    `display list` gives each display's `id`, `uuid`, `name`, `isBuiltin`, `resolution`, `brightness`, `maxBrightness`, `brightnessBackend`, `connected` and, where Crisp controls it, `volume`. The backend is how Crisp sets brightness right now: `builtin` (also Apple displays such as the Studio Display), `ddc` (the monitor's own backlight), `software` (dimming in the picture, also used for HDR), or `unknown` while Crisp has not yet settled whether DDC works.

    ## Commands and their rules

    `brightness get <display>` and `brightness set <display> <percent>`: 0 to 100. A value above 100 works only while Extra Brightness is on and eligible, up to the live `maxBrightness`; anything past it is refused, not clamped. A set counts as a manual change, like the slider, and clears the active preset. The reply means Crisp took the request, not that the panel was read back.

    `brightness boost get|set <display> [on|off]`: Extra Brightness (the HDR headroom on XDR MacBooks and HDR monitors). `get` returns `eligible` and `enabled`, which can differ for a moment while capability changes. `on` is refused when the display is not eligible; `off` always works on a connected display. Turning it on for an external can take a few seconds while HDR settles.

    `hdr get|set <display> [on|off]`: only for externals that show Crisp's HDR toggle; the built-in panel and externals without HDR modes are refused. `set` reads the state back and says so if it cannot tell.

    `display disconnect|connect|toggle <display>`: the menu's Disconnect Display and Reconnect. Apple Silicon only. A disconnect that would leave no active display is refused. A display that Crisp holds disconnected is gone from every macOS list, so `display list` shows it with `connected:false` and its last-known id: address it by uuid. Asking for the state a display is already in succeeds and changes nothing. The reply can take a few seconds.

    `display input list <display>` and `display input set <display> <input>`: input select over DDC, the menu's Input row. `list` gives `inputs` (each a `value` and a `name`, from what the monitor reports, else a standard list) and `current`, the input this Mac is on, or null when Crisp cannot read it. The first `list` for a monitor reads its capabilities and can take half a minute. `set` takes a name (`HDMI 1`, `hdmi1`, `dp2`, `usb-c`) or a number, decimal (`17`) or hex (`0x11`). The monitor then shows the other computer, and Crisp disconnects the display so macOS frees its space; the reply's `connected` says whether it did (not on the last active display). `display connect <display>` brings it back and switches the monitor to this Mac. A `set` is refused when Crisp cannot read the Mac's input and nobody chose it in the menu.

    `display rotation get <display>` and `display rotation set <display> 0|90|180|270`: the menu's Rotation row, the built-in included (virtual displays and Intel Macs are refused). `get` gives `rotation` with `degrees`. Only that display turns; the others keep their mode and rotation, and a display beside it moves to stay beside it. Asking for the rotation it is already at succeeds and changes nothing. The reply comes after the window server has answered, with the rotation read back.

    `display mode list|get <display>` and `display mode set <display> <width>x<height> [--refresh <hz>|variable] [--hidpi on|off]`: the menu's Resolution list. `list` gives `modes` (each with `logicalWidth`, `logicalHeight`, `refreshRate`, `isHiDPI`, and `isDefault` on the display's default mode) and the display with its current `resolution`; the Smooth Scaling sizes that need a mirror are not in it. `set` takes only a mode from the list. Without `--hidpi` it uses the default mode at the display's own size, and at another size the HiDPI mode when there is one; without `--refresh` it keeps the current rate when the size has it, else the highest. `--refresh <hz>` picks the fixed rate, and `--refresh variable` the mode with `isVariableRefresh` at that size (refused when the size has none). The reply comes after the display has changed and gives the display with its new `resolution`.

    `volume get <display>`, `volume set <display> <percent>` and `volume mute <display> on|off`: the menu's Volume slider, for a monitor with speakers that takes volume over DDC. `display list` gives `volume` for such a display and leaves it out for the others, which are refused; a TV that takes only volume keys over HDMI-CEC is one of the others. Mute is volume 0 with the level remembered, so `mute off` puts the level back.

    `image get|set|reset <display>`: Image Adjustment, the software sliders in the menu. `set <display> <setting> <value>` changes one: `saturation`, `contrast`, `gamma`, `gain`, `temperature` (-100 to 100, 0 is neutral; `saturation` -100 is grayscale and 100 is double; `temperature` -100 is 2000 K warm, 100 is 12000 K cool), `red-gamma`, `green-gamma`, `blue-gamma`, `red-gain`, `green-gain`, `blue-gain` (-100 to 100), `quantization` (2 to 256, 256 is off) or `invert` (`on`/`off`). Out of range is refused, not clamped. It is the same as moving the slider, so it clears the active preset. `reset` is Reset All. Every reply names the display (`displayID`, `uuid`, `name`) and returns all values; `get` also returns `paused`, true while the user has paused the adjustments in the menu. The display must be connected.

    `preset list` and `preset apply <preset>`: the presets saved in Crisp. `list` gives each preset's `id`, `name`, `captures` (what applying it changes: `resolution`, `brightness`, `arrangement`, `imageAdjustment`, `hdr`, `connection`, `color`, `nightShift`, `trueTone`), `displays` (the uuids it has settings for) and `active`. `apply` takes an id or a name in any case; a name two presets share is refused, so use the id. It is the same as clicking the preset in the menu. The reply comes after the preset is applied, and `skippedDisplays` lists the preset's displays that were not connected. When a connected display does not take the preset's size, the command fails with an error that names the display and the size; the rest of the preset is applied, and the preset is not `active`. A preset with `connection` turns displays on and off first, as Disconnect and Reconnect do, and a display it turns off is not listed as skipped. An apply while another one runs is refused.

    `virtual list`, `virtual on <virtual>` and `virtual off <virtual>`: the virtual displays saved in Crisp. `list` gives each one's `id`, `name`, `width`, `height`, `refreshRate`, `hiDPI` (Start in HiDPI), `active`, and `displayID` while it is on. `on` and `off` take an id or a name, matched like `preset apply`, and are the menu's Activate and Deactivate: `off` removes the screen and keeps it saved. Asking for the state it is already in succeeds and changes nothing.

    `virtual create --width <pixels> --height <pixels> [--refresh 50|60|75|120|144] [--hidpi|--no-hidpi] [--name <name>]`: the + in Advanced Settings > Virtual Displays. The display is saved and turned on; the reply is the display as `list` gives it, with its `id` and `displayID`. Sizes run 640 to 8192 by 480 to 8192, the refresh rate defaults to 60, and `--hidpi` (start at half size) needs an even width and height. `virtual reconfigure <virtual>` takes the same options and keeps what you leave out; one that is on is created again at the new size, with the same identity. `virtual remove <virtual>` deletes it, as - does in the window. Each display you create stays saved until it is removed, so remove the ones a script made when it is done with them.

    ## Safety

    Do not retry a command that changes state when its reply is lost or times out. It may have been applied. Read the state first (`display list`, `display mode get`, `volume get`, `brightness boost get`, `hdr get`, `image get`, `preset list`, `virtual list`), then decide.

    A preset can change resolution, arrangement, HDR and the color profile as well as brightness, and turn displays off. Only apply a preset the user named.

    A disconnect takes a screen away from the user. Only disconnect a display when the user asked for that display by name or uuid, and never the last one they are looking at. An input switch takes the screen away the same way: only switch when the user asked for it.
    Turning a virtual display off, removing it or reconfiguring one that is on moves the windows on it to another screen: only do it when the user asked. A rotation turns the picture on a screen the user may be looking at: only rotate when the user asked for that display. A mode change resizes every window on that screen: only set a mode the user asked for.

    ## Examples

    ```sh
    # Dim every external to 40 %
    crispctl display list --json | jq -r '.displays[] | select(.isBuiltin | not) | select(.connected) | .uuid' |
      while read -r uuid; do crispctl brightness set "$uuid" 40; done

    # Toggle one monitor by uuid (a KVM or Stream Deck button)
    crispctl display toggle FF162E67-65FC-436E-8AF5-7D87A8F20A4F

    # Switch to the Night preset (from a Shortcuts automation or a launchd job at 21:00)
    crispctl preset apply Night
    ```
    """#
}
// swiftlint:enable line_length
