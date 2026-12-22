# Flipper One wallpaper for macOS

The Flipper One desktop wallpaper, alive on a Mac: the dolphin made of LCD tiles, with the device's own menus scrolling behind it.

![The wallpaper](docs/preview.gif)

It is a real wallpaper extension. It sits in **System Settings → Wallpaper → Dynamic Wallpapers** next to Apple's own, with a colour menu, and needs no menu-bar icon and no login item.

- Drawn live with Metal, not a video.
- Ten colours, plus your system accent colour.
- Stops drawing when windows cover the desktop, and in Low Power Mode.

## Install

Download the app from [Releases](https://github.com/ssecsd/flipperone-macos-wallpaper/releases), unzip it and move it to `/Applications`. It is not notarized by Apple, so macOS blocks it the first time you open it: allow it in **System Settings → Privacy & Security** with **Open Anyway**.

Or build it yourself. You need the Xcode command line tools (`xcode-select --install`).

```bash
git clone https://github.com/ssecsd/flipperone-macos-wallpaper.git
cd flipperone-macos-wallpaper
./build.sh install
open "/Applications/Flipper Wallpaper.app"
```

The app only opens the Wallpaper settings. Under Dynamic Wallpapers click **Show All**, pick **Flipper**, then choose a colour at the top.

After updating from an older version, log out and back in: macOS may hold on to the old wallpaper and show nothing for the colour you had.

Keep the app in `/Applications`: the wallpaper lives inside it. To uninstall, choose another wallpaper and delete the app.

## Compatibility

Tested on macOS 27.0 on an Apple M3. It is built for macOS 26 and later, but 26 has not been tried.

Apple has no public API for wallpaper extensions. This one uses a private interface, so a macOS update may break it.

## Render frames

The app can also write raw BGRA frames to stdout, for stills and clips. A height greater than the width gives an upright layout for phones.

```bash
"/Applications/Flipper Wallpaper.app/Contents/MacOS/FlipperWallpaper" --frames 1920 1080 30 0 300 run 0 orange \
  | ffmpeg -f rawvideo -pix_fmt bgra -s 1920x1080 -r 30 -i - -pix_fmt yuv420p wallpaper.mp4
```

The arguments are width, height, frames per second, start time, frame count, mode (`still`, `intro` or `run`), logo time shift, and colour (a preset, `accent` or `#rrggbb`).

## Layout

| Path | What it is |
|---|---|
| `Sources/Scene.swift` | The scene: geometry, menus, colours, shaders, renderer |
| `Sources/main.swift` | The host app and the frame writer |
| `Extension/` | The wallpaper extension that macOS talks to |
| `Resources/` | Menu and dolphin bitmaps, icon, thumbnail |

## Credits

- The original wallpaper and the Flipper One interface graphics are by Flipper Devices, from the MIT-licensed wallpaper package in Flipper OS and from [flipctl](https://github.com/flipperdevices/flipctl).
- The way into System Settings comes from [Phosphene](https://github.com/kageroumado/phosphene) by kageroumado (MIT). `Extension/Protocol.h` and `Extension/SettingsTypes.swift` are adapted from it; see `Extension/LICENSE-Phosphene`.

This is a personal project, not an official Flipper Devices product. "Flipper" and the dolphin logo belong to their owner; the licence below does not cover trademarks.

## License

[MIT](LICENSE)
