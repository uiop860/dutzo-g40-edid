# dutzo-g40-edid

Fixes macOS Retina HiDPI scaling and 16:9 letterboxing on the **Dutzo G40-IP120QL** (`5120 × 2160 @ 120Hz`) connected to Apple Silicon Macs.

## Why this exists

The factory EDID shipped on the G40-IP120QL advertises a 27" 16:9 4K display in its base block:

- **Block 0 physical size:** `60 × 33 cm` (16:9) instead of `93 × 39 cm` (21:9)
- **Block 0 preferred timing:** `3840 × 2160 @ 60Hz` (16:9) plus CEA-861 `3840 × 2160 @ 120Hz` (`VIC 118`)
- **Block 2 DisplayID:** `5120 × 2160 @ 120Hz` isn't marked preferred, and `@100Hz` has a `16:9` aspect flag instead of `64:27`

Because of that, macOS flags `3840 × 2160` as native and letterboxes custom 21:9 HiDPI resolutions (`3840 × 1620`, `3440 × 1440`, `3360 × 1418`) with black bars on top and bottom.

## How it works

1. **`scripts/generate_assets.py`** patches the G40-IP120QL factory EDID (keeping all four factory `5120 × 2160` DisplayID timings intact while fixing the 21:9 dimensions and removing the bogus 16:9 4K native descriptors) and generates the `scale-resolutions` override plist (`DisplayProductID-120`) for `3840 × 1620`, `3440 × 1440`, and `3360 × 1418` HiDPI.
2. **`src/g40_edid.swift`** uses macOS's `IOAVServiceSetVirtualEDIDMode` on `DCPAVServiceProxy` (`Location: External`) to inject the patched EDID whenever the G40-IP120QL is connected with its factory EDID (login, wake from sleep, or cable replug). Other monitors are ignored, and already-patched state is a no-op. It also intercepts macOS brightness up/down keys in 10% steps, one HUD segment per press (`Option+Shift` for 1% steps) to control the G40's hardware backlight via DDC/CI (`IOAVServiceWriteI2C`/`IOAVServiceReadI2C`) with a native-style HUD.
3. **`mise run install`** installs `g40-edid` + `patched_edid.bin` into `~/.local/share/dutzo-g40-edid/` and registers a user LaunchAgent (`com.oliverstaehr.dutzo-g40-edid`).

## Brightness keys setup

To let the LaunchAgent intercept your Mac's brightness up/down keys, grant **Accessibility** permission once in:

- **System Settings → Privacy & Security → Accessibility** → add `~/.local/share/dutzo-g40-edid/g40-edid`

The running daemon automatically detects the permission within a few seconds—no restart needed. You can also query or set brightness from the CLI:

```bash
~/.local/share/dutzo-g40-edid/g40-edid brightness        # Read current brightness
~/.local/share/dutzo-g40-edid/g40-edid brightness 60     # Set to 60%
~/.local/share/dutzo-g40-edid/g40-edid brightness +10    # Increase by 10%
```

## Usage

```bash
mise run build            # Generate EDID/plist and compile Swift binary
mise run test             # Verify EDID checksums, plist, and binary
mise run install          # Build and install/reload the LaunchAgent
mise run install-override # Install/update /Library/Displays/.../DisplayProductID-120 (sudo)
mise run status           # Check LaunchAgent state, active EDID, and resolution
mise run reset            # Immediately revert to the factory EDID
mise run uninstall        # Remove LaunchAgent and installed files
```

## Customizing scaled resolutions

Edit `CUSTOM_HIDPI_RESOLUTIONS` in `scripts/generate_assets.py`, then run:

```bash
mise run install
mise run install-override
```

Then reboot or replug the monitor for macOS to pick up new `scale-resolutions` entries.
