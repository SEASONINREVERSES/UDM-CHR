# UDM-CHR

Single-file installer that builds an **Arch Linux ARM chroot desktop** on a rooted Android phone
using **Termux + KernelSU**, with a **Termux:X11** display, PulseAudio sound and
**Turnip/Zink** GPU acceleration for Adreno GPUs (with automatic llvmpipe fallback).

Written for a Samsung Galaxy S23 Ultra (Adreno 740). Other Adreno devices may work but are untested.

## Features

- One script (`udm.sh`) carries the whole installer; the launchers are generated at install time.
- Resumable stages with marker files, so re-running does not redo finished work.
- Desktop choices: plasma, xfce (default), mate, lxqt, enlightenment, openbox.
- 16 GB sparse ext4 image, `e2fsck` before every mount, private mount propagation.
- Passwords are generated or supplied, written to a `0600` file, and removed after `chpasswd`.
- Optional AUR bootstrap (fakeroot-tcp, yay, pamac) and Turnip Mesa from lfdevs/mesa-for-android-container.

## Requirements

- Android phone with root via KernelSU (Termux must be granted superuser).
- Termux and the Termux:X11 Android app.
- About 18 GB free on `/data`.

## Install

Run as the normal Termux user (never as root):

    chmod +x udm.sh
    ./udm.sh                      # interactive desktop picker
    ./udm.sh --de xfce            # choose a desktop directly
    ./udm.sh --de xfce --no-gpu --no-aur

| Flag | Meaning |
| --- | --- |
| `--de NAME` | plasma, xfce, mate, lxqt, enlightenment, openbox |
| `--no-gpu` | skip the Turnip stage (llvmpipe software rendering) |
| `--no-aur` | skip the fakeroot-tcp / yay / pamac stage |

Environment overrides: `UDM_PASS` (initial password, no colons or newlines), `UDM_SKIP_MD5=1`
(accept a download with no checksum), `TURNIP_URL` (custom Turnip package archive).

## Usage

| Command | Purpose |
| --- | --- |
| `udm-start` | mount the chroot, start PulseAudio and Termux:X11, enter the desktop |
| `udm-start --stop` | stop X11/Pulse and unmount everything |
| `udm-root` | root shell in the chroot (or one-shot: `udm-root "pacman -Syu"`) |

Files: image at `/data/local/mld-native/arch-s23.img`, state and logs in `~/.udm/`,
user password in `~/.udm/linuxuser.pass`.

## Known upstream quirks

- Arch Linux ARM's `os.` and `mirror.` subdomains present TLS certificates without matching names,
  so the installer downloads from the apex domain `https://archlinuxarm.org`.
- Third-party Termux repos (such as TUR) can briefly serve mismatched indexes; the installer retries and continues.
- If Zink fails its probe, the session falls back to llvmpipe automatically.

## Security notes

- A chroot is not an isolation boundary; `/dev` is bind-mounted from the host.
- `linuxuser` has passwordless sudo inside the chroot.
- AUR packages are built from unreviewed PKGBUILDs, and fakeroot-tcp is bootstrapped with checksum/PGP checks skipped.
- Turnip packages come from a third-party repository; the installer verifies the release SHA-256 when GitHub provides one.
- Use at your own risk. Rooting and chroot work can brick or wipe a device; back up first.

## Credits

[lfdevs/mesa-for-android-container](https://github.com/lfdevs/mesa-for-android-container) (Turnip/Mesa builds),
Arch Linux ARM, Termux and Termux:X11.

## License

MIT. See `LICENSE`.
