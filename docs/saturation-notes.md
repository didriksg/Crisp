# Per-display saturation

Saturation is available in each display's Image Adjustment panel. The slider applies on release: -100% is grayscale, 0% is neutral, and +100% doubles saturation. Pause Adjustments and Reset All include saturation. Values are saved by display UUID and can be captured in presets; older presets default to neutral saturation.

Saturation mixes color channels, so it uses a separate click-through overlay with the private Core Animation `colorSaturate` filter rather than the existing per-channel gamma tables. The implementation follows Crisp's OSD backdrop and per-display overlay patterns. Overlays are removed when inactive and rebuilt after wake or display reconfiguration.

Mirrored displays pause saturation to avoid affecting their copies. If the private APIs are unavailable, the display remains unfiltered. Dedicated CLI and Shortcuts saturation parameters are outside this change. HDR, Extra Brightness, protected video, and multiple-display behavior need further hardware testing.

Validation: the slider was tested manually, and `make check` passed (363 unit tests, SwiftLint, x86_64 typechecking, and localization checks).
