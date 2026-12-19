# Paperless Printer (hardened fork)

A network printer in a container that saves every job as a PDF. Phones, tablets and computers
discover it via AirPrint/Bonjour (IPP), print to it, and the PDF lands in a directory, for
example the consume folder of [paperless-ngx](https://github.com/paperless-ngx/paperless-ngx).

This is a fork of [jak/paperless-printer](https://github.com/jak/paperless-printer) that runs
**without root and without any Linux capabilities**. See [What the fork changes](#what-the-fork-changes).

- Works with iOS/iPadOS, macOS, Windows, Android and Linux (IPP, AirPrint, IPP Everywhere)
- Colour PDFs; US Letter by default, A4 and other paper sizes on request
- Files appear **atomically** (never half-written) and never replace an existing file
- File names come from the document title: `Invoice 42-job_7.pdf`
- Configured entirely through environment variables; no admin interface at all

## Quick start

You need Docker with the Compose plugin on Linux.

```sh
git clone https://github.com/carlos-sarmiento/paperless-printer.git
cd paperless-printer
```

Edit the network settings at the top of [`docker-compose.yml`](docker-compose.yml) (LAN
interface, subnet, a free IP, and the networks allowed to print), then:

```sh
mkdir output && sudo chown 1003:1003 output
docker compose up -d
```

To build the image from this checkout instead of pulling it, uncomment `build: .` in
`docker-compose.yml` and run `docker compose up -d --build`.

To try it without changing any network settings (no AirPrint discovery; add the printer by
URL), use a bridge network with a published port:

```sh
mkdir output && sudo chown 1003:1003 output
docker run -d --name paperless-printer --user 1003:1003 \
  --cap-drop ALL --security-opt no-new-privileges:true \
  --read-only --tmpfs /run --tmpfs /tmp --tmpfs /var/spool \
  -p 631:631 -e CUPS_ALLOW_FROM="@LOCAL 192.168.0.0/16" \
  -v "$PWD/output:/mnt/output" \
  ghcr.io/carlos-sarmiento/paperless-printer:latest
```

Then add `ipp://<docker-host>:631/printers/Paperless` as a printer, or test from the Docker
host (with the CUPS client tools installed) with `lp -h localhost:631 -d Paperless some.pdf`.
`@LOCAL` admits connections that reach the container from the Docker bridge (the host itself,
and LAN clients when Docker's userland proxy hides their address); replace `192.168.0.0/16`
with your LAN.

Print to **Paperless** from any device on the network. PDFs appear in `./output`, owned by the
container's uid:gid.

| Example | Use it when |
|---|---|
| [`docker-compose.yml`](docker-compose.yml) | One printer with its own LAN IP (macvlan) |
| [`examples/macvlan`](examples/macvlan/docker-compose.yml) | The same, minimal |
| [`examples/paperless`](examples/paperless/docker-compose.yml) | Feed paperless-ngx directly |

The printer gets its own LAN address so AirPrint/Bonjour discovery works without host
networking, published ports, capabilities or any host change. The Docker host itself can't
reach a macvlan container's IP (kernel isolation); every other device can.

Without discovery (a bridge network with a published port), add the printer manually as
`ipp://<host>:631/printers/Paperless`. **On a bridge network `CUPS_ALLOW_FROM` does not protect
you:** Docker's userland proxy makes every connection appear to come from the bridge gateway, so
any machine that can reach the published port can drop PDFs into the output directory. Publish
on one LAN address only (`-p 192.168.0.10:631:631`, never a bare `-p 631:631` on a host with
a public or untrusted interface) and limit who can reach that port with the host firewall. Prefer
macvlan, where cupsd sees real client addresses and `CUPS_ALLOW_FROM` works.

**Host networking** (`network_mode: host`) also works, but needs one host change: Docker only
lowers the unprivileged-port floor in a container's own network namespace, so with host
networking the host's `net.ipv4.ip_unprivileged_port_start` (Linux default 1024) applies and a
process without capabilities can't bind 631. Set it to 631 or lower on the host, e.g.
`sysctl -w net.ipv4.ip_unprivileged_port_start=631` (persist it in `/etc/sysctl.d/`). The
container checks this at start and stops with that advice instead of failing silently.

Image: `ghcr.io/carlos-sarmiento/paperless-printer:latest` (and `:<commit sha>`), published by CI
from `master` after the smoke test passes.

## Running it

The container must run as a **non-root uid:gid** (`--user`, or `user:` in Compose). It refuses
uid 0 and gid 0. Every process (tini, cupsd, the filters, the backend and avahi-daemon) runs as
that one user, so the PDFs are owned by it: use the uid:gid of whatever consumes them (for
paperless-ngx, its `USERMAP_UID`/`USERMAP_GID`) so the consumer can delete them.

Recommended runtime settings, all exercised by the smoke test:

```yaml
user: "1003:1003"
cap_drop: [ALL]               # no capabilities are needed
security_opt: [no-new-privileges:true]
read_only: true
tmpfs: [/run, /tmp, /var/spool]
sysctls:                      # IPv4 only (optional; also needs IPV6=no, the default)
  net.ipv6.conf.all.disable_ipv6: 1
  net.ipv6.conf.default.disable_ipv6: 1
```

cupsd binds port 631 without `CAP_NET_BIND_SERVICE` because Docker sets
`net.ipv4.ip_unprivileged_port_start=0` in each container's own network namespace (bridge,
macvlan). That does not apply to host networking (see above) or necessarily to other runtimes;
the container checks the floor at start and stops with a clear message if 631 is out of reach.

The output directory must exist, be mounted, and be writable by the container's uid:gid; the
container stops at start-up with a clear message otherwise. If it becomes unwritable later
(full, read-only), jobs wait in the queue, are retried every 30 seconds, and the healthcheck
reports unhealthy until delivery works again.

## Configuration

| Variable | Default | Description |
|---|---|---|
| `PRINTER_NAME` | `Paperless` | Name shown to clients (max 63 bytes, no `#`) |
| `PRINTER_ID` | `Paperless` | CUPS queue name, part of the URL `/printers/<id>` |
| `PRINTER_LOCATION` | empty | Location shown to clients |
| `PRINTER_UUID` | random, stored in `/var/spool` | Fixed printer identity. Set it when `/var/spool` is a tmpfs, or clients see a new printer after each restart |
| `PAPER_SIZE` | `Letter` | Default paper: `Letter`, `Legal`, `Executive`, `Statement`, `Tabloid`, `A3`, `A4`, `A5`, `A6`, `B5`, `Env10`, `EnvDL` |
| `OUTPUT_DIR` | `/mnt/output` | Where PDFs are written |
| `OUTPUT_LABEL` | `2` | File names: `0` `Title.pdf`, `1` `job_7-Title.pdf`, `2` `Title-job_7.pdf` |
| `UMASK` | `0022` | Mode of the PDFs (`0022` gives `0644`, `0027` gives `0640`) |
| `CUPS_ALLOW_FROM` | `@LOCAL` | Who may print: space-separated CIDRs, names, `@LOCAL` or `all`. Loopback is always allowed |
| `CUPS_SERVER_ALIAS` | `*` | Accepted `Host` header names |
| `CUPS_LOG_LEVEL` | `warn` | CUPS log level |
| `AVAHI_ENABLED` | `yes` | Advertise via mDNS/Bonjour (`_ipp._tcp` and `_universal._sub._ipp._tcp`) |
| `IPV6` | `no` | Listen and advertise on IPv6 too |
| `TZ` | `UTC` | Time zone for logs |

Printing is anonymous, so `CUPS_ALLOW_FROM` is the access control: keep it to the networks that
should be able to drop documents into the output directory.

## What the fork changes

Upstream runs PID 1 as root with eight capabilities (`CHOWN`, `DAC_OVERRIDE`, `FOWNER`,
`SETUID`, `SETGID`, `KILL`, `NET_BIND_SERVICE`, `SYS_CHROOT`) because cups-pdf has to
switch to the job's user, Avahi drops root and chroots, and a root mover chowns each PDF.

This fork:

- **Replaces cups-pdf** with a small CUPS backend (`vprint`). cups-filters converts every
  format (PDF, PostScript, AirPrint URF, PWG raster, JPEG/PNG, text) to PDF; the backend checks
  the PDF with `pdfinfo`, writes it to a hidden temporary file in the output directory and
  renames it into place. No staging area, no separate mover process, no completion markers.
- **Runs everything as one non-root uid:gid** with **no capabilities**, `no-new-privileges`
  and a read-only root filesystem. There are no setuid programs in the path and nothing to
  chown: the PDFs are owned by the running uid.
- **Removes all administration.** No web interface, no admin account or password, no
  `/admin` paths (they are denied even to local clients) and no queue changes over IPP. The
  queue is configured from environment variables at every start.
- Runs **avahi-daemon** without dropping privileges or chrooting (`--no-drop-root
  --no-chroot`), without D-Bus, and IPv4-only by default.
- Defaults to the queue `Paperless`, US Letter, colour, `@LOCAL` clients, IPv4 only.
- Drops `PUID`/`PGID` (use `--user`), `CUPS_ADMIN_*`, `CUPS_WEB_INTERFACE`,
  `ADVERTISED_HOST`, `AVAHI_IPV6` (now `IPV6`), the Unraid template and the GitHub workflows.

## How it works

- **cupsd** accepts IPP jobs on 631 and runs cups-filters to turn each document into PDF.
- The queue's PPD (`rootfs/etc/vprint/ppd/vprint.ppd`) describes a colour PDF device with
  borderless page sizes; it has no JCL or PJL, so the PDF reaches the backend unchanged.
- The **vprint backend** (`rootfs/usr/lib/cups/backend/vprint`) names the file from the job
  title, publishes it atomically, and tells CUPS to retry the job when the output can't be
  written, or to cancel it when the document didn't convert.
- **avahi-daemon** advertises the printer from a static service file.
- **vprint-healthcheck** checks cupsd, the queue, delivery and Avahi.

## Development

```sh
test/lint.sh     # hadolint, shellcheck, compose and XML validation
test/smoke.sh    # builds the image and runs the end-to-end suite
```

GitHub Actions ([`.github/workflows/ci.yml`](.github/workflows/ci.yml)) runs both on every
pull request and on `master` (amd64 and arm64), and publishes the image to GHCR from `master`
only after they pass.

## Credits

This is a fork of [jak/paperless-printer](https://github.com/jak/paperless-printer), which
grew out of [zix99/virtual-cups-printer](https://github.com/zix99/virtual-cups-printer).
The project history before the fork is theirs.

The image bundles [CUPS](https://github.com/OpenPrinting/cups),
[cups-filters](https://github.com/OpenPrinting/cups-filters), Ghostscript, Poppler,
[Avahi](https://github.com/avahi/avahi) and [tini](https://github.com/krallin/tini) from
Debian, each under its own licence.

## Security

See [SECURITY.md](SECURITY.md). Report vulnerabilities privately; do not open public issues
for them.

## License

MIT, like upstream (SPDX: `MIT`). See [LICENSE](LICENSE): copyright the virtual-cups-printer
and paperless-printer contributors, and Carlos G. Sarmiento for the changes in this fork.
