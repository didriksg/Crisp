# Design doctrine

Why Crisp looks and behaves the way it does, grounded in what Apple actually
documents. This is our core design reference: when a UI decision is unclear,
check it against the frame and element rules below before inventing something.

## What Crisp is

Crisp is a **trailing-side menu bar extra**: a status item on the right of the
menu bar (near the notch), not an app menu on the left and not a Dock app. It
runs as `LSUIElement` and its click opens a custom `NSPanel` styled as a
Control Center-class glass panel: brightness sliders, resolution and refresh
lists, presets, color, arrangement, virtual displays.

It is deliberately "too complex for a menu." That single fact decides most of
the design, because Apple documents a different pattern for that case than for a
simple menu bar dropdown.

## What Apple documents (the grounding)

Everything here is directly from Apple, and it covers more than we first
assumed. Sources are linked so the reasoning can be re-checked.

1. **The shape is sanctioned.** SwiftUI's
   [MenuBarExtra](https://developer.apple.com/documentation/SwiftUI/MenuBarExtra)
   `.window` style is described as: "For more complex or data rich menu bar
   extras, you can use the `window` style, which displays a popover-like window
   from the menu bar icon that contains standard controls. You define the layout
   and contents of those controls." That is Crisp's exact shape. We use a custom
   `NSPanel` instead of the SwiftUI scene (for positioning and glass control),
   but the design intent is the documented one.

2. **Menu vs popover.** The HIG menu bar extras guidance: a menu bar extra shows
   an icon, and uses a menu when the content is simple, a popover/window when it
   is too rich for a menu. Crisp is the rich case, so a panel is correct rather
   than an `NSMenu`.

3. **Menus.** The [Menus HIG](https://developer.apple.com/design/human-interface-guidelines/menus)
   gives the rules we reuse inside the panel: a **checkmark shows an attribute
   currently in effect**; use **icons sparingly, and all-or-none** within a
   group; prefer a **submenu or disclosure over indentation** for depth.

4. **Panels.** The [Panels HIG](https://developer.apple.com/design/human-interface-guidelines/panels)
   is the closest element-level guidance for what goes *inside* the panel:
   - "Use a panel to give people quick access to important controls or
     information related to the content they're working with."
   - "**Prefer simple adjustment controls in a panel.** Avoid including controls
     that require typing text or selecting items... Instead, consider using
     controls like **sliders and steppers**."
   - Prefer a standard panel over a HUD when you have real controls, because most
     system controls do not match a HUD's dark translucent look.

5. **Materials / Liquid Glass.** The Materials guidance: glass belongs on the
   **functional layer** (navigation, chrome), and the **content layer uses
   standard system materials**, not stacked glass. So the panel backdrop is
   glass; the content on it is not.

6. **Control Center controls.** The [Controls HIG](https://developer.apple.com/design/human-interface-guidelines/controls/)
   (macOS-supported) documents the only third-party Control Center surface: a
   single control tile (symbol + title + value) added via WidgetKit. It is *not*
   a spec for a custom multi-control panel.

## The gap (stated honestly)

Apple documents the **shape** (MenuBarExtra `.window`: a data-rich popover with
your layout and standard controls) and the **elements** (Panels: prefer sliders;
Menus: checkmarks and icon discipline; Materials: glass on the functional layer
only). Apple does **not** publish a spec for the Control Center-style
multi-module glass panel itself. That surface is private system UI. The
documented third-party analogs are the MenuBarExtra `.window` popover and the
single Control Center control tile.

So Crisp sits on the documented shape and dresses it to feel like Control
Center. That is legitimate emulation of system UI, and the point of this doc is
to keep the emulation honest: every element inside the panel should trace to a
documented rule (Menus, Panels, Materials), even though the overall Control
Center look does not have its own third-party spec.

## Element doctrine

What we do, and the rule it traces to.

- **Glass only on the backdrop.** The panel uses `NSGlassEffectView` (regular).
  Content sits on standard materials. The expanded display-detail region is a
  full-width shaded band (`NSColor.labelColor` at 8% opacity, painted on the
  block's clip layer by `PanelCanvas.tintBands()`), not a floating rounded card.
  *Materials HIG: content layer uses standard materials, no glass-on-glass.*
  The OSD banner (OSDBannerService) is the one surface outside the panel that samples what is behind it. On macOS 26 it is not glass: no glass material can hold the system HUD's backdrop, which is softened far less than any of them soften it, so the banner blurs its own backdrop under a flat grey. On macOS 27 the system offers a glass variant that can hold that backdrop, and the banner draws the capsule with it (`OSDBannerService.makeGlassView`); the panel is no longer the only glass in the app there.

- **Selection is a one-click checkmark list.** Resolution, refresh rate, preset,
  and color profile are flat checkmark lists (leading checkmark column), not
  nested `.menu` pickers that cost two clicks. *Menus HIG: checkmark shows the
  attribute in effect; disclosure over indentation.* These are genuine discrete
  selections with no slider analog, which is why they are lists and not the
  sliders the Panels HIG prefers.

- **Adjustment is a slider.** Brightness and image adjustment use sliders. *This
  is the direct match to the Panels HIG "prefer sliders and steppers."*

- **Icons are uniform chips.** Section rows use 26pt circular icon chips
  consistently, satisfying the all-or-none rule rather than icons on some rows
  and not others. *Menus HIG: icons sparingly, all-or-none.*

- **Depth expands in place.** `ExpandableRow` with a chevron expands sections
  inline instead of pushing a second navigation level. *Menus HIG: disclosure
  over indentation/depth.*

- **Display rows come in headed groups.** A display's detail rows are split into Picture, Color, Brightness and Connection, each opened by a divider and a `SectionHeader`, the way the Battery menu heads Energy Mode. A group with no row on that display gets no header. *Menus HIG: group related items, with a header where it helps.*

- **Empty states are centered.** "No virtual displays yet" is centered, the
  native empty-state idiom, not an orphaned indented row.

- **Single editor at a time.** Preset editing is an accordion: opening one edit
  form closes any other. Matches how native inline editors behave.

## The Advanced Settings window

Crisp is a menu bar app, and everything a person needs to use it is in the panel. The panel's Settings section keeps the settings people change often. Its last row, "Advanced Settings…", opens a separate window with the tabs General and Keyboard, plus Displays while an external display is connected. Cmd-, on the panel opens it too, and so does opening Crisp again while it runs (from Finder, Spotlight or the Dock), which is the way in when the menu bar icon is hidden. General > Show in Menu Bar brings the icon back, and while the icon is hidden (by that switch or by macOS) the switch carries a line that says Crisp works from the menu bar. The Displays tab shows the connected external displays as pictures in a row, as System Settings > Displays does, sized and shaped like the real displays, with the selected one's settings below; the row scrolls sideways when they do not fit, so names are never cut short. A setting that cannot apply is hidden, not greyed out, and a tab with nothing to show is not there. A setting that depends on a panel switch shows in the window only while that switch is on (the absolute brightness ratio needs Show Combined Brightness).

The window has every setting, as System Settings has every setting that Control Center also shows; the panel repeats only what a person changes often, and what is set once or rarely is in the window only (Didrik, 2026-11-18). One display setting is in Advanced Settings only, because it is set once: Automatically adjust brightness. The window also has a display's Brightness slider, Input and Disconnect (Didrik, 2026-11-19). Panel only: applying a preset, the volume sliders, and settings that belong with a panel control (Smooth Scaling with the resolution slider, Image Adjustment with its sliders). In this document, "the panel" is the menu bar menu and "Advanced Settings" is the window. Nothing done in the panel hides anything in the window: a row is hidden only for hardware that is not there, or under a switch in the same section of the window. Its default must be right, because many people never open the window. Tools > Virtual Displays keeps an on/off switch per virtual display, and its last row, Manage Virtual Displays…, opens the window's Virtual Displays tab, where they are created, edited and deleted. An ask that a feature needs before it works at all stays in the panel, where everyone sees it: the Accessibility switch for the brightness keys is there while access is missing, and the choice of which displays the keys adjust is in the window. A person who never opens the window misses nothing they need. A new per-display option for an unusual monitor goes on that monitor's page in the Displays tab, not on the display card.

The panel rules above (expand in place, checkmark lists, icon chips) are for the panel only. The window is a standard macOS settings window: toolbar tabs and grouped forms, with no glass and no icon chips. How it is built and opened is in `docs/best-practice/settings-window.md`.

## The deliberate exception

Preset names use a **text field**. This is the one element that runs against the
Panels HIG ("avoid controls that require typing text"). It stays because naming
genuinely needs free text and there is no adjustment-control equivalent for a
name. It is kept minimal (a single inline field), and it is a conscious
tradeoff, not an oversight. If a rename ever felt heavy, the honest move is to
make it rarer (rename on demand) rather than to pretend a slider could name a
preset.

## Open items

- The preset-name text field is the standing exception to the Panels HIG.
- The Refresh Rate section icon (`speedometer`) is the weakest glyph; a better
  symbol would tighten the icon set.
- ~~If SwiftUI's `MenuBarExtra` `.window` ever matches our custom panel on
  positioning and glass, migrating onto it would put Crisp on the exact
  documented path instead of emulating it with a custom `NSPanel`.~~
  Resolved August 2026: an isolated spike showed `MenuBarExtra` `.window`
  jumps during animated resize on macOS 26 at any duration, on top of its
  non-disableable materialize animation. The custom panel stays; its resize
  machinery is documented in `panel-resize.md`.
