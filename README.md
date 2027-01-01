<p align="center">
  <img src="assets/icon.png" width="128" height="128" alt="Convmog app icon: six saffron petals on a white glass tile">
</p>

<h1 align="center">Convmog</h1>

<p align="center">
  Hold <kbd>⇧</kbd> while dragging any file and drop it on a format.<br>
  The converted file lands next to the original — made on your Mac, never uploaded.
</p>

<p align="center">
  <picture>
    <source media="(max-width: 600px)" srcset="assets/demo-phone.svg">
    <img src="assets/demo.svg" width="100%" alt="A photo is dragged out of a Finder window. Shift is held and a white glass wheel of formats appears around the cursor. The HEIC wedge lights up, the file is dropped, and photo.heic appears next to the original with a 4.2 MB to 1.1 MB size note.">
  </picture>
</p>

## Install

Paste this into Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/MSreeGaneshNaik/convmog/main/install.sh | bash
```

It downloads the source, builds Convmog on your Mac with Apple's own Swift compiler, puts it in Applications and opens it. About a minute, no account, no dependencies. Look for the petal mark in the menu bar and choose **Open at Login** to keep it running.

Convmog needs macOS 13 or later and Apple's Command Line Tools. If they're missing, the installer opens Apple's installer for you — run the same line again when it finishes.

### Update

Run the same line again. It compares the version you have with the latest on GitHub: if they match it says **Convmog is up to date** and stops; if not, it downloads, rebuilds and replaces the app in place, keeping your settings. The menu bar menu shows your version, like **Version 1.6 · built 2 Jan 2027**, and **About Convmog** has the details. **Check for Updates…** in it asks GitHub for you: if there's a newer version, it asks whether to update now, and **Update** runs the install line in Terminal for you. To rebuild even when you're up to date, put `CONVMOG_FORCE=1` in front of `bash`: `curl -fsSL … | CONVMOG_FORCE=1 bash`.

## How it works

| You | Convmog |
|---|---|
| Drag a file and hold <kbd>⇧</kbd> | A wheel blooms around the cursor with only the formats this file can become |
| Move over a wedge | It lifts toward you, the trackpad ticks, and the centre names the action |
| Add <kbd>⌥</kbd> | The wheel swaps to tools: compress, crop, resize, rotate, strip metadata and more |
| Let go on a wedge | The result is saved beside the original and a pill shows the size before and after |
| Let go anywhere else | Nothing happens — it was an ordinary drag |
| Click the pill | Finder opens with the new file selected |
| Right-click files in Finder → **Convert with Convmog** | The same choices as a menu, which also works with the arrow keys and Return |

**Convert with Convmog** sits under Quick Actions or Services in Finder's right-click menu. To give it a keyboard shortcut, open System Settings → Keyboard → Keyboard Shortcuts → Services.

<p align="center">
  <picture>
    <source media="(max-width: 600px)" srcset="assets/modes-phone.svg">
    <img src="assets/modes.svg" width="100%" alt="Two white glass wheels for the same photo. Holding shift shows formats: JPG, HEIC, TIFF, GIF, BMP, ICO, ICNS and PDF. Adding option shows tools: Compress, Half size, 1080p, Square, Rotate, Flip, Mono, No EXIF and ZIP.">
  </picture>
</p>

## Everything in the wheel

| Drag | <kbd>⇧</kbd> Formats | <kbd>⇧</kbd> <kbd>⌥</kbd> Tools |
|---|---|---|
| **Images** — HEIC, PNG, JPG, RAW, PSD, WebP, TIFF, SVG… | JPG, PNG, HEIC, TIFF, GIF, BMP, ICO, ICNS, PDF | Compress, Half size, 1080p, Crop, Square, Rotate, Flip, Mono, No EXIF, ZIP |
| **PDF** | PNG pages, JPG pages, DOCX, RTF, TXT, and ICO, ICNS for a one-page PDF | Compress, Merge, Crop, Split, Rotate, OCR, Cover, Clean, ZIP |
| **Video** — MP4, MOV, M4V | MP4, MOV, M4V, GIF, M4A, WAV | 720p, HEVC, 540p, Mute, Frame, Clean, Join, ZIP |
| **Audio** — MP3, M4A, WAV, AIFF, FLAC | M4A, WAV, AIFF, FLAC | Compress, Mono, Ringtone, Join, ZIP |
| **Documents** — DOCX, RTF, HTML, ODT, TXT, Markdown | PDF, DOCX, TXT, RTF, HTML, ODT, DOC | Merge, Crop (to a PDF), ZIP |
| **Archives** — ZIP, TAR.GZ, 7Z, RAR | Extract | — |
| **Several images and PDFs together** | — | Merge into one PDF, ZIP |
| **Anything else, including folders** | — | ZIP |

Drag several files of the same kind and the action runs on each one, four at a time (videos one at a time); a file already in the format you picked is left as it is. Merge and Join combine files in the order you dragged them. **ICO** and **ICNS** hold every size Windows and macOS use, and a wide logo is fitted inside the square instead of cut to its middle. Drag a vector logo, an SVG or a one-page PDF, and each size is drawn from the vector, so even the 1024px icon is sharp. SVG works on the macOS versions that can read SVG files; the self-test says whether yours can. **Crop** opens a small window beside the wheel with your picture, the empty edges already trimmed as a starting point. Drag the corners or edges to resize, drag inside to move it, or drag anywhere else for a new area; press **Done** (or Return) to crop, Esc to leave the file alone. A PDF gets the same area on every page; a document is laid out as a PDF first.

## Private by design

Every conversion runs on your Mac with frameworks Apple ships — ImageIO, PDFKit, AVFoundation and Core Image — plus the built-in `afconvert`, `textutil`, `ditto`, `zip` and `tar`. Your files are never uploaded. Convmog's only network request is the update check, and it runs only when you choose **Check for Updates…**. HTML files and web archives are converted without loading the web images and stylesheets they link to. It never overwrites anything: if `photo.heic` exists, you get `photo 2.heic`.

## More formats with ffmpeg

```bash
brew install ffmpeg
```

Convmog picks it up on its own, no restart needed. Videos gain MP3, WebM, MKV and AVI; audio gains MP3, OGG, Opus and a Normalize tool; images gain WebP output where macOS can't write it; and MKV, WebM, AVI, OGG and Opus files become things you can drag in.

## Uninstall

```bash
pkill -x Convmog
rm -rf /Applications/Convmog.app
```

## Build from source

```bash
git clone https://github.com/MSreeGaneshNaik/convmog.git
cd convmog
./build.sh             # build and launch from ./build
./build.sh --install   # or install into /Applications
./build.sh --check     # build and self-test only, as CI does on every push
```

There is no Xcode project — just `swiftc` and about 3,500 lines of Swift. A release raises the version in [`Resources/Info.plist`](Resources/Info.plist); `build.sh` adds the build (the commit) and the build date.

| File | What it does |
|---|---|
| [`Sources/App.swift`](Sources/App.swift) | Entry point, menu bar, colour palette and the spring helpers |
| [`Sources/DragWatcher.swift`](Sources/DragWatcher.swift) | Notices a ⇧-drag anywhere on the Mac, with no special permissions |
| [`Sources/Wheel.swift`](Sources/Wheel.swift) | The wheel: material disc, wedges, hover, and the drop itself |
| [`Sources/HUD.swift`](Sources/HUD.swift) | The status pill at the bottom of the screen |
| [`Sources/Catalog.swift`](Sources/Catalog.swift) | Which wedges each kind of file gets |
| [`Sources/Engine.swift`](Sources/Engine.swift) | Every conversion and tool |
| [`Sources/CropPanel.swift`](Sources/CropPanel.swift) | The crop window: the picture, the area you drag, Done and Cancel |
| [`Sources/SelfTest.swift`](Sources/SelfTest.swift) | Runs the real engine on real test files (Flip, Rotate, Crop, orientation, batches, PDF pages at every rotation, icons, documents, ZIP…); `build.sh` runs it and won't install a build that fails |

## Good to know

- The first time you convert something on the Desktop or in Documents or Downloads, macOS asks Convmog for access to that folder. Allow it so Convmog can save next to your files.
- With **Reduce Motion** on, the springs become gentle cross-fades.
- `build.sh` signs the app locally. Rebuilding gives it a new signature, so macOS may ask for folder access again.

## Credits

The petal mark is Jericho's. The ⇧-drag radial gesture was inspired by Tangerine, a Mac app by Leap Studio. Convmog is an independent, from-scratch implementation.

## License

Convmog is open source under the [MIT License](LICENSE).
