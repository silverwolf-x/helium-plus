# Helium Browser Portable Edition

![GitHub Actions Workflow Status](https://img.shields.io/github/actions/workflow/status/Silverwolf-x/helium-plus/main.yml?event=schedule&label=daily%20build)
![GitHub Release](https://img.shields.io/github/v/release/Silverwolf-x/helium-plus?display_name=release&logo=googlechrome&label=Helium%2B%2B)
![GitHub Release](https://img.shields.io/github/v/release/Bush2021/chrome_plus?display_name=release&logo=github&label=Chrome%2B%2B)

A portable browser built on [Helium Browser](https://github.com/imputnet/helium-windows) and [Chrome++](https://github.com/Bush2021/chrome_plus).

Helium is a privacy-focused Chromium fork fully compatible with Chrome extensions. The official Windows build is not portable — user data is stored under `C:\Users\[Name]\AppData\Local`. This project integrates Chrome++ (DLL injection for portability and tab enhancements) to package Helium as a truly portable browser, keeping all data within its own directory.

Thanks to [PanDaDaTech](https://github.com/PanDaDaTech) for their [fork](https://github.com/PanDaDaTech/Helium-Portable), which served as a reference.

**Features:**
- Portable profile — `Data` and `Cache` directories stay inside the app folder
- Tab enhancements (double-click to close, scroll to switch tabs, etc.)
- Hotkey remapping and boss-key support
- No installation required — run from any folder
- Only `zh-CN` and `en-US` locale packs included to reduce size
- Automated daily builds via GitHub Actions

**Update cycle:**
- Checks [Helium Windows](https://github.com/imputnet/helium-windows) for new releases every day at 08:00 UTC+8
- Automatically builds and publishes when a new Helium version is detected (always pulls the latest Chrome++ at the same time)
- Manual trigger creates a draft release
- Version format: `{helium_version}+{chrome_plus_version}`

**Updating an installed copy:**
- Run `update.cmd` in the portable folder (`update.cmd --check-only` only reports whether a newer release exists). It downloads the latest release, verifies it, closes only the Helium processes started from this folder, and swaps `App/` atomically. `Data/` and `Cache/` are never touched.
- Downloads and extraction happen in a hidden `.helium_update_work_*` folder next to `App/` (same drive, so the new `App/` is moved in rather than copied) and are deleted on every exit path. Leftovers of an interrupted run, including the `%TEMP%\helium_update_*` folders left by older updaters, are cleaned up on the next run.
- The updater updates itself: after a successful update, a newer `update.ps1`/`update.cmd` from the release replaces the installed pair. Copies installed before this feature need both files replaced by hand once.


---

## License

GPL-3.0. See [LICENSE](LICENSE).

Both source projects are GPL-3.0:
- [Helium Windows](https://github.com/imputnet/helium-windows)
- [Chrome++](https://github.com/Bush2021/chrome_plus)
