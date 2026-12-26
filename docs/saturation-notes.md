# Per-display saturation

The Image Adjustment panel includes Saturation, using its existing -100…+100 slider convention: -100 is grayscale, 0 is neutral, +100 doubles saturation. Like the other adjustment rows, dragging changes the displayed value; releasing commits the adjustment. Pause and Reset All include saturation.

GammaAdjustment carries the value through UUID-keyed persistence and captured presets. Its decoder defaults missing fields so presets written before saturation remain readable. CLI/Shortcuts image-setting schemas are unchanged; saturation can be captured/applied through presets, but has no dedicated CLI or Shortcuts parameter in this change.

GammaService continues to own adjustment state and delegates saturation to a main-actor overlay service. The per-channel transfer tables cannot implement saturation because it mixes channels. The new renderer follows OSDBannerService's CAFilter/CABackdropLayer approach and EDROverlayManager's per-screen window pattern. It replaces the layer and filter on each commit, as the standalone prototype did to make compositor changes visible.

The private filter is applied in a transparent, click-through window over the chosen NSScreen. Windows are removed at neutral, pause, reset, sleep, invalidation and quit, and rebuilt on wake/screen reconfiguration. DisplayManager's existing UUID-based invalidation and reapply paths handle reconnects and reused display IDs. Mirrored screens are intentionally not filtered to avoid affecting their copies; the saved value resumes outside mirroring. Unsupported private APIs leave the screen unfiltered.

## Validation

Legacy preset decoding, saved-state round trip, neutral reset, and saturation interpolation are covered by SaturationAdjustmentTests. The full application is built directly from the feature sources with Xcode 27.3 and its macOS 27.3 SDK. No generated-source patches, compatibility defines, or older-SDK pin are used. The full Xcode 27.3 compile and app signature verification passed; the binary reports SDK 27.3. Focused headless model checks passed again with this toolchain. The full Xcode test suite and visual/hardware tests have not been run.

Hardware validation should cover release-to-apply, pause/reset, restart persistence, independent values on two displays, reconnect/ID swaps, mirroring, sleep/wake, fullscreen/Spaces, and interaction with gamma adjustments, software dimming, Extra Brightness, HDR and protected video.

## Local test build

Run `./scripts/build-saturation-local.sh` with full Xcode installed. It selects Xcode through DEVELOPER_DIR (default /Applications/Xcode.app/Contents/Developer) and uses that toolchain's current macOS SDK. It builds the actual project sources; no older-SDK workaround is present.

The output is build/Crisp Saturation Test.app, Apple Silicon and ad-hoc signed. The script uses the installed Crisp bundle as a resource template and replaces its application binary and pinned Sparkle framework. It does not regenerate Shortcuts metadata or rebuild crispctl; those interfaces are unchanged by this feature.

Quit installed Crisp and Display Manager before opening the test copy. It retains Crisp's bundle identifier and shares its settings. Automatic updater checks are disabled in the test bundle. Do not enable Launch at Login for this temporary copy. Nothing is installed, committed or pushed automatically.
