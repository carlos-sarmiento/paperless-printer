# syntax=docker/dockerfile:1
# Hardened fork of jak/paperless-printer: runs as any non-root uid:gid with no Linux
# capabilities, a read-only root filesystem and no-new-privileges. Nothing in the container
# ever runs as root.
FROM debian:trixie-slim

ARG VERSION=dev
ARG REVISION=unknown

LABEL org.opencontainers.image.title="paperless-printer" \
      org.opencontainers.image.description="Non-root AirPrint/IPP network printer that saves every job as a PDF, e.g. into a paperless-ngx consume directory" \
      org.opencontainers.image.source="https://github.com/carlos-sarmiento/paperless-printer" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}"

# cups-filters converts every client format (PDF, PostScript, AirPrint URF, IPP Everywhere PWG
# raster, JPEG/PNG, text) to PDF, and the vprint backend publishes that PDF. There is no
# cups-pdf: it must run as root to switch to the job's user, and this image never has root.
# `upgrade` applies current Debian security updates on every build. Package versions are
# deliberately unpinned (DL3008) so security updates are picked up.
# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get -y upgrade \
 && apt-get install -y --no-install-recommends \
      avahi-daemon \
      cups \
      cups-client \
      cups-core-drivers \
      cups-daemon \
      cups-filters \
      cups-ipp-utils \
      gettext-base \
      ghostscript \
      poppler-utils \
      tini \
      tzdata \
 && rm -rf /var/lib/apt/lists/* \
 # ssl-cert (a cups-daemon dependency) generates a snakeoil key pair at install time, which
 # would be identical in every copy of this image. CUPS generates its own per-container cert.
 && rm -f /etc/ssl/private/ssl-cert-snakeoil.key /etc/ssl/certs/ssl-cert-snakeoil.pem \
 # Avahi: no D-Bus in the container; publish only our static service file.
 && sed -i 's/^#\?enable-dbus=.*/enable-dbus=no/' /etc/avahi/avahi-daemon.conf \
 && rm -f /etc/avahi/services/*.service \
 # Everything written at runtime lives under /run, so the root filesystem can be read-only:
 # pristine copies stay in /usr/local/share/vprint/dist and /etc points into /run/vprint.
 # passwd and group are generated at start so the avahi account maps to the running uid
 # (avahi-daemon insists that its runtime directory belongs to "avahi").
 && dist=/usr/local/share/vprint/dist \
 && mkdir -p "$dist" \
 && mv /etc/cups /etc/avahi /etc/passwd /etc/group "$dist/" \
 && ln -s /run/vprint/etc/cups /etc/cups \
 && ln -s /run/vprint/etc/avahi /etc/avahi \
 && ln -s /run/vprint/passwd /etc/passwd \
 && ln -s /run/vprint/group /etc/group \
 && rm -f /etc/passwd- /etc/group- /etc/shadow- /etc/gshadow- /etc/papersize \
 && ln -s /run/vprint/etc/papersize /etc/papersize \
 # Writable by any uid. A read-only deployment mounts tmpfs on these, and Docker gives a tmpfs
 # the mode of the directory it covers.
 && rm -rf /var/spool/cups \
 && chmod 1777 /run /var/spool /tmp \
 && chmod -R a+rX "$dist"

COPY --chmod=0755 rootfs/usr/local/bin/ /usr/local/bin/
COPY --chmod=0755 rootfs/usr/lib/cups/backend/vprint /usr/lib/cups/backend/vprint
COPY rootfs/etc/vprint/ /etc/vprint/
COPY rootfs/usr/share/cups/mime/vprint.convs /usr/share/cups/mime/vprint.convs
# Build-context files may carry the builder's umask (e.g. 0600); any uid must read them.
RUN chmod -R a+rX /etc/vprint /usr/share/cups/mime/vprint.convs

ENV PRINTER_ID=Paperless \
    PRINTER_NAME=Paperless \
    PRINTER_LOCATION="" \
    PRINTER_UUID="" \
    PAPER_SIZE=Letter \
    TZ=UTC \
    OUTPUT_DIR=/mnt/output \
    OUTPUT_LABEL=2 \
    UMASK=0022 \
    CUPS_LOG_LEVEL=warn \
    CUPS_ALLOW_FROM=@LOCAL \
    CUPS_SERVER_ALIAS="*" \
    AVAHI_ENABLED=yes \
    IPV6=no

# No VOLUME: OUTPUT_DIR is configurable, so mount it explicitly.
EXPOSE 631

HEALTHCHECK --interval=30s --timeout=10s --start-period=20s --retries=3 \
  CMD ["/usr/local/bin/vprint-healthcheck"]

# Only a default (never uid 1000): run it as the uid:gid that should own the PDFs, e.g. the
# consumer's, so it can delete consumed files.
USER 1003:1003

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/vprint-entrypoint"]
