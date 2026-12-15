# Contributing

## Layout

| Path | What it is |
|---|---|
| `Dockerfile` | Image definition (Debian trixie-slim, CUPS, cups-filters, Ghostscript, Avahi, tini) |
| `rootfs/usr/local/bin/vprint-entrypoint` | Validates env vars, renders config, supervises cupsd and Avahi |
| `rootfs/usr/lib/cups/backend/vprint` | CUPS backend: validates the PDF and publishes it atomically into `OUTPUT_DIR` |
| `rootfs/usr/local/bin/vprint-healthcheck` | Docker `HEALTHCHECK` |
| `rootfs/etc/vprint/ppd/vprint.ppd` | The queue's PPD (colour PDF device, page sizes) |
| `rootfs/etc/vprint/templates/` | Config templates rendered with `envsubst` at start |
| `test/smoke.sh` | End-to-end test: runs the image hardened as an arbitrary uid, prints over IPP from a second container and checks the results |
| `test/lint.sh` | hadolint, shellcheck, compose and XML validation |
| `docs/adr/` | Architecture decisions |

## Runtime state

The root filesystem is read-only in every supported deployment. Everything written at runtime
goes to `/run`, `/tmp` or `/var/spool`, which the image makes world-writable (sticky) so any
uid can use them. `/etc/cups`, `/etc/avahi`, `/etc/papersize`, `/etc/passwd` and `/etc/group`
are symlinks into `/run/vprint`, seeded on each start from `/usr/local/share/vprint/dist`.
`passwd` and `group` are generated so that `vprint` and `avahi` name the running uid:gid
(avahi-daemon requires its runtime directory to belong to the `avahi` account).

## Rules

- Nothing may require root or a capability. The smoke test runs the image as an odd uid:gid
  with `--cap-drop ALL`, `no-new-privileges` and a read-only root; keep it that way.
- Every behaviour change needs a smoke-test check.
- Floating base and tool image tags, no digest pins.
