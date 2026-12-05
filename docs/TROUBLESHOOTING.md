# Troubleshooting

Logs: `~/.udm/install.log` (installer) and `~/arch_ignition.log` (launcher).

**curl (60) SSL: no alternative certificate subject name matches 'os.archlinuxarm.org'**
Upstream certificate issue. Use the apex domain `https://archlinuxarm.org/os/...` (the default here).

**apt "Hash Sum mismatch" on a third-party repo (e.g. tur.kcubeterm.com)**
Transient mirror mid-sync. Re-run; the installer retries the index refresh and continues.

**pacman TLS errors inside the chroot**
Switch the mirrorlist to http (package signatures are still verified):

    udm-root "sed -i 's|https://mirror\.archlinuxarm\.org|http://mirror.archlinuxarm.org|' /etc/pacman.d/mirrorlist"

**Download interrupted**
Re-run `./udm.sh`; the partial tarball is resumed and checked against its md5.

**Desktop is slow (software rendering)**
Check the session output for `[GPU] Turnip + Zink` versus `llvmpipe`.
Run `udm-root "ldd /usr/lib/libgallium-*.so | grep 'not found'"` to look for Mesa/LLVM mismatches.

**Unmount fails**
`udm-start --stop` keeps the loop device attached when a mount is busy. Close any shell inside the chroot and retry.
