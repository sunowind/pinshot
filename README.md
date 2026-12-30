# Pinshot

**English** · [简体中文](README.zh-CN.md)

Pinshot is a lightweight screenshot and annotation tool for Apple Silicon Macs. Capture a region, mark it up, and pin it above other windows for reference. Everything runs locally, and Pinshot keeps no screenshot history by default.

Pinshot runs in the background and shows a menu bar icon by default. Its global shortcuts work even when another app has focus.

| To | Default controls |
| --- | --- |
| Capture and copy | Press ⌘⇧X and drag to select a region. Double-click the selection, press Return, or press ⌘C to copy. |
| Pin a screenshot | Press ⌘P or click Pin (置顶) after selecting a region. Your clipboard stays unchanged. |
| Pin an image from the clipboard | Press ⌘⇧V. |
| Work with a pinned image | Drag to move, scroll or pinch to zoom, press ⌘0 to reset the zoom, ⌘C to copy at full resolution, or double-click to close. |

macOS requires Screen Recording permission for your first capture. From the menu bar, you can capture a region, capture the display under the pointer, or start a 3- or 5-second timer. In Preferences (偏好设置), you can record shortcuts, check permissions, enable launch at login, and choose a quick-save folder. If a shortcut conflicts with another app, record a different combination.

To hide the menu bar icon, open **Preferences → General** (偏好设置 → 通用) and enable **Hide menu bar icon** (隐藏菜单栏图标). Global shortcuts stay active, and the setting persists across restarts. To restore the icon, open Pinshot again from Finder or Spotlight while it’s running. This opens Preferences, where you can turn the setting off. Find the version and build number under **Preferences → About** (偏好设置 → 关于).

## Build and install

Requires Apple Silicon, macOS 15 or later, and Xcode Command Line Tools 16.3 or later. To try Pinshot from source, run these commands from the repository root.

```sh
scripts/build.sh
open build/Pinshot.app
```

For everyday use, run `scripts/install.sh --open`. **Save any pinned images you want to keep first.** The script rebuilds Pinshot, stops the installed copy if it’s running, replaces `/Applications/Pinshot.app`, and launches it. Omit `--open` to install without launching.

You can also install the latest release with Homebrew:

```sh
brew install --cask sunowind/tap/pinshot
```

Release builds use ad hoc signing, so macOS may ask for Screen Recording permission again after reinstalling or upgrading. Update with `brew upgrade --cask --greedy sunowind/tap/pinshot`.

The first build downloads and verifies Blood 0.0.26, installs it in `.local-tools/`, fetches the locked dependencies, and links the Blood skill into the project. The build script uses the signing identity specified by `PINSHOT_CODESIGN_IDENTITY` if set. Otherwise, it looks for an identity with Pinshot in its name, then falls back to any available identity. If none is available, it uses ad hoc signing. You may need to grant permissions again after reinstalling.

## Capture and annotate

Hover over a window to preview its bounds, then click to snap the selection to it. Press Tab to cycle through candidates or hold Option to temporarily disable edge snapping. You can drag a selection across displays, resize it by dragging an edge or handle, or hold Space and drag to move it. Annotations stay anchored to the original image when the selection moves.

| Tools | Keys, in order |
| --- | --- |
| Select, rectangle, ellipse, line, arrow | V, R, O, L, A |
| Pen, highlighter, redaction, spotlight, magnifier | P, M, B, H, G |
| Numbered marker, text, color picker | N, T, I |

- **Edit** a selected annotation by dragging, resizing, or changing its style. Use the arrow keys to nudge it or Delete to remove it. Press ⌘Z to undo and ⇧⌘Z to redo. Pinshot remembers colors, stroke widths, and font sizes.
- **Text and color** — While typing, Return commits the text, Esc discards the current input, and ⌘C copies only text. The color picker can copy hex or RGB values.
- **Save** with ⌘S to export a PNG and finish editing. Quick save skips the dialog and numbers files to avoid name collisions. If you cancel or saving fails, the editor stays open. Saving leaves the clipboard unchanged.
- **Cancel** exits immediately. Esc first cancels the current action or clears the selection. Press it again to exit.

## Pinned images

Press ⌘P to pin a capture. With the pinned image focused, press ⌘C to copy it at its original resolution, including annotations. Use ⌘+ and ⌘- to zoom, or ⌘0 to reset the zoom. Press ⌘S to save a PNG and keep the window open. Esc or ⌘W closes it. You can also right-click to copy, save, reset the zoom, or close.

Press ⌘N with a pinned image focused to start another capture. Pinshot hides existing pins during capture and restores them when the capture finishes, is canceled, or fails. If you request another capture while editing, Pinshot reuses the active editor. Clipboard pin requests wait in a queue and read the clipboard only when their turn arrives.

## Command line and demos

For everyday use, open the app normally. For scripts and development, choose one mode per invocation.

```sh
open -g -n build/Pinshot.app --args --capture
open -g -n build/Pinshot.app --args --clipboard
build/Pinshot.app/Contents/MacOS/Pinshot --help
```

| Argument | Behavior |
| --- | --- |
| No arguments | Run in the background with saved shortcuts. The initial defaults are ⌘⇧X and ⌘⇧V. |
| `--capture`, `--clipboard` | Capture a region or pin an image from the system clipboard, respectively. |
| `--standalone` | Run in the background with saved shortcuts. Optionally supply two distinct letters. For example, `--standalone G H` sets ⌘⇧G and ⌘⇧H. |
| `--command` | Switch to command-only mode, hide the menu bar icon, and release global shortcuts. Exit when work is complete and no windows remain. Launch without arguments to resume background mode. |
| `--edit`, `--demo`, `--sample` | Try the editor, two pinned images, or a pinned preset crop, respectively. These demos use generated images and require no Screen Recording permission. Manually copying still writes to the system clipboard. |

Launches from the same app path forward capture, pin, and mode changes to the running instance. When you invoke the executable directly, a forwarding process exits with code 0 once the request is accepted. The main process reports the outcome. Delivery failures return 8. After a timeout, check the open windows before retrying to avoid duplicate pins. Unknown or extra arguments return 64.

## Development and verification

The menu bar process handles global shortcuts and local commands. It launches the same executable as a worker on demand for capture, editing, pinned images, and preferences. In background mode, the worker exits after about two seconds of inactivity.

| Path | Responsibilities |
| --- | --- |
| [pinshot/](pinshot/) | App entry point, event loop, editor, text handling, and style preferences |
| [capture](pkg/capture/) · [edit](pkg/edit/) | Multi-display capture, selection and snapping, annotations, undo and redo, and image compositing |
| [pin](pkg/pin/) · [pinclip](pkg/pinclip/) | Pinned window interactions, clipboard access, and PNG input and output |
| [launch](pkg/launch/) · [hotkey](pkg/hotkey/) · [desktop_ui](pkg/desktop_ui/) | Interprocess commands, shortcuts, menu bar, preferences, and notifications |
| [scripts/](scripts/) · [packaging/](packaging/) · [spikes/](spikes/) | Build and verification scripts, packaging templates, and standalone probes |

Run `scripts/verify.sh` to check and lint Blood code, run tests and native probes, build the app, and verify its signature and startup behavior. See the [validation notes](docs/native-validation.md) for probes that require a desktop session and for known limitations.

[GitHub Actions](.github/workflows/verify.yml) runs the same script on pushes to `main` and on pull requests. Changes limited to Markdown files or `docs/` are skipped. You can also start a run manually under **Actions → Verify**. Pushing a `v*` tag that matches `CFBundleShortVersionString` in `packaging/Info.plist` runs [Release](.github/workflows/release.yml) to build with ad hoc signing and publish `Pinshot.zip`.

Further reading in Chinese · [Acceptance checklist](docs/roadmap.md) · [Archived plans and prototypes](docs/archive/README.md) · [Contributor guidelines](AGENTS.md)
