# 2. Run without root: replace cups-pdf with a CUPS backend

- Status: accepted (supersedes the cups-pdf part of ADR 1; CUPS 2.4 with a PPD queue stays)
- Date: 2026-12-15

## Context

Upstream runs PID 1 as root with eight capabilities. Each is there for one component:
cups-pdf must run as root to `setuid()` to the job's user (`SETUID`, `SETGID`, `CHOWN`,
`DAC_OVERRIDE`); avahi-daemon drops root and chroots (`SYS_CHROOT`); the mover chowns PDFs
to `PUID:PGID` (`CHOWN`, `FOWNER`); cupsd binds 631 (`NET_BIND_SERVICE`).

The fork's goal is a container with no root process and no capabilities.

## Decision

- Every process runs as the container's uid:gid. Ownership of the PDFs follows from that, so
  nothing is chowned.
- cups-filters converts each document to PDF and a small backend (`vprint`) publishes it:
  validate with `pdfinfo`, write a hidden temporary file in `OUTPUT_DIR`, rename it into place
  without replacing anything. The backend returns "retry" when the output can't be written and
  "cancel" when the document didn't convert, so CUPS does the queueing and retrying that the
  mover used to do.
- The queue uses its own PPD: a colour PDF device with `*cupsFilter2` from
  `application/vnd.cups-pdf`, and no JCL/PJL (the stock Generic PDF PPD prepends PJL).
- avahi-daemon runs with `--no-drop-root --no-chroot`. It still requires its runtime
  directory to belong to the `avahi` account, so `/etc/passwd` is generated at start with
  `avahi` mapped to the running uid.
- cupsd binds 631 unprivileged: Docker sets `net.ipv4.ip_unprivileged_port_start=0` in each
  container network namespace.
- No administration at all: the queue is rendered from environment variables at every start.

## Consequences

- The PDFs are owned by the container's uid:gid; deployers pick it with `--user`.
- The title comes straight from the job (`argv[3]`) instead of an IPP lookup, so there is no
  mover, no staging directory and no marker files to forge.
- cupsd keeps a converted job in its spool until the backend succeeds; a tmpfs spool loses
  undelivered jobs on restart (as upstream's did).
