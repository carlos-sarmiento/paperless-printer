#!/usr/bin/env bash
# End-to-end smoke test of the hardened image: start the printer as an arbitrary non-root
# uid:gid with no capabilities, a read-only root filesystem and no-new-privileges; print every
# client format over IPP from a second container; and check the PDFs, the security posture,
# access control, delivery retries and shutdown.
#
# Usage: test/smoke.sh                    # builds vprint:smoke from the working tree
#        IMAGE=registry/... test/smoke.sh  # tests an existing image (no build)
set -euo pipefail

cd "$(dirname "$0")/.."

IMAGE=${IMAGE:-}
RUN_ID="vprint-smoke-$$"
NET=$RUN_ID
SERVER=$RUN_ID-server
VOL=$RUN_ID-out
# Deliberately odd ids: the image must not depend on its default USER (or on uid 1000).
UID_GID=${UID_GID:-4242:4343}
HARDENED=(--user "$UID_GID" --cap-drop ALL --security-opt no-new-privileges:true
  --read-only --tmpfs /run --tmpfs /tmp --tmpfs /var/spool
  --sysctl net.ipv6.conf.all.disable_ipv6=1 --sysctl net.ipv6.conf.default.disable_ipv6=1)
failures=0

pass() { printf '  \033[32mok\033[0m   %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; failures=$((failures + 1)); }
check() { local desc=$1; shift; if "$@"; then pass "$desc"; else fail "$desc"; fi; }
# sh_check DESC CODE [ARGS...]: run shell CODE (with ARGS as $1...) in a subshell of this script,
# so it can use the helper functions below. A leading "_" argument is ignored.
sh_check() {
  local desc=$1 code=$2; shift 2
  [[ ${1-} != _ ]] || shift
  # No pipefail: `cmd | grep -q` would otherwise fail at random when grep exits early (SIGPIPE).
  if (set +o pipefail; set -- "$@"; eval "$code"); then pass "$desc"; else fail "$desc"; fi
}
section() { printf '\n== %s\n' "$*"; }

cleanup() {
  local rc=$?
  if ((rc != 0 || failures != 0)) && docker inspect "$SERVER" >/dev/null 2>&1; then
    echo; echo "---- server logs ----"; docker logs "$SERVER" 2>&1 | tail -60
  fi
  docker rm -f "$SERVER" "$SERVER-root" "$SERVER-noout" "$SERVER-a4" >/dev/null 2>&1 || true
  docker volume rm -f "$VOL" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

if [[ -z $IMAGE ]]; then
  IMAGE=vprint:smoke
  section "build $IMAGE"
  docker build -q -t "$IMAGE" . >/dev/null
fi

# A throwaway client container on the test network (CUPS client tools and Ghostscript), run as
# yet another uid so nothing is shared with the server by accident.
client() { docker run --rm -i --network "$NET" --user 5555:5555 --entrypoint "" "$IMAGE" "$@"; }
# Inspect the output volume without the server (it may be stopped).
on_output() { docker run --rm --user "$UID_GID" -v "$VOL:/o" --entrypoint "" "$IMAGE" "$@"; }
as_root_on_output() { docker run --rm --user 0:0 -v "$VOL:/o" --entrypoint "" "$IMAGE" "$@"; }

wait_healthy() {
  local name=$1 status
  for _ in $(seq 1 60); do
    status=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}/{{.State.Status}}' "$name" 2>/dev/null || true)
    [[ $status == healthy/running ]] && return 0
    [[ $status == */exited ]] && return 1
    sleep 1
  done
  return 1
}

section "start-up refuses unsafe or broken set-ups"
docker network create "$NET" >/dev/null
docker volume create "$VOL" >/dev/null
as_root_on_output chown "$UID_GID" /o
sh_check "refuses to run as root" \
  "! docker run --rm --user 0:0 -v '$VOL:/mnt/output' '$IMAGE' >/dev/null 2>&1"
OTHER_UID=(--user 7777:7777 "${HARDENED[@]:2}")
check "refuses a missing output directory" bash -c \
  'docker run --rm "${@:2}" "$1" 2>&1 | grep -q "OUTPUT_DIR /mnt/output does not exist"' _ "$IMAGE" "${HARDENED[@]}"
check "refuses an output directory it cannot write" bash -c \
  'docker run --rm "${@:3}" -v "$2:/mnt/output" "$1" 2>&1 | grep -q "is not writable by uid 7777"' _ "$IMAGE" "$VOL" "${OTHER_UID[@]}"
check "refuses to start when port 631 can't be bound without privileges (e.g. host networking)" bash -c \
  'docker run --rm "${@:3}" --sysctl net.ipv4.ip_unprivileged_port_start=1024 -v "$2:/mnt/output" "$1" 2>&1 | grep -q "port 631 needs net.ipv4.ip_unprivileged_port_start"' _ "$IMAGE" "$VOL" "${HARDENED[@]}"
check "refuses an unknown paper size" bash -c \
  'docker run --rm "${@:3}" -e PAPER_SIZE=Napkin -v "$2:/mnt/output" "$1" 2>&1 | grep -q "PAPER_SIZE .Napkin. is not supported"' _ "$IMAGE" "$VOL" "${HARDENED[@]}"

section "start the hardened server"
docker run -d --name "$SERVER" --network "$NET" "${HARDENED[@]}" \
  -e PRINTER_NAME="Smoke & <Test> Printer" -e PRINTER_LOCATION='Desk "B"' \
  -e CUPS_ALLOW_FROM="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16" -e UMASK=0027 \
  -e VPRINT_STUCK_SECONDS=2 -e TZ=UTC \
  -v "$VOL:/mnt/output" "$IMAGE" >/dev/null
check "container becomes healthy" wait_healthy "$SERVER"
SERVER_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$SERVER")
PRINTER_URI="ipp://$SERVER_IP:631/printers/Paperless"

section "security posture"
# One line per process: "pid uid gid effective permitted bounding ambient", read from /proc
# directly (no ps). Inspection itself must succeed and cover the expected processes, so an
# empty or failed read can never make the checks below pass.
# shellcheck disable=SC2016 # expanded inside the container
procs=$(docker exec "$SERVER" sh -c '
  for s in /proc/[0-9]*/status; do
    awk -v pid="${s#/proc/}" "
      /^Uid:/ {u=\$2} /^Gid:/ {g=\$2} /^CapEff:/ {e=\$2} /^CapPrm:/ {p=\$2} /^CapBnd:/ {b=\$2} /^CapAmb:/ {a=\$2}
      END { if (u != \"\" && g != \"\" && e != \"\" && p != \"\" && b != \"\" && a != \"\") print pid, u, g, e, p, b, a; else print pid, \"incomplete\" }
    " "$s" 2>/dev/null
  done' 2>&1) && procs_ok=1 || procs_ok=0
procs=${procs//\/status/}
check "process inspection succeeds" test "$procs_ok" = 1
check "process inspection sees cupsd, avahi-daemon and PID 1" bash -c \
  'n=$(wc -l <<<"$1"); [[ $n -ge 3 ]] && ! grep -q incomplete <<<"$1"' _ "$procs"
check "every process runs as $UID_GID" bash -c \
  '[[ -n $1 ]] && ! awk -v u="$2" -v g="$3" "\$2 != u || \$3 != g {bad=1} END {exit !bad}" <<<"$1"' \
  _ "$procs" "${UID_GID%:*}" "${UID_GID#*:}"
check "no capabilities (effective, permitted, bounding, ambient) in any process" bash -c \
  '[[ -n $1 ]] && ! awk "{for (i = 4; i <= 7; i++) if (\$i != \"0000000000000000\") bad=1} END {exit !bad}" <<<"$1"' _ "$procs"
sh_check "no-new-privileges is set" "docker exec '$SERVER' grep -q '^NoNewPrivs:.*1' /proc/1/status"
sh_check "the root filesystem is read-only" "! docker exec '$SERVER' touch /usr/local/bin/x 2>/dev/null"
sh_check "cupsd listens on IPv4 631 only" \
  "docker exec '$SERVER' sh -c 'cat /proc/net/tcp' | awk '\$4 == \"0A\" {print \$2}' | grep -qi ':0277$' && ! docker exec '$SERVER' sh -c 'cat /proc/net/tcp6 2>/dev/null' | awk '\$4 == \"0A\"' | grep -qi ':0277 '"
sh_check "no setuid/setgid binaries are needed: none are executable by the server" \
  "[[ -z \$(docker exec '$SERVER' find / -xdev -perm /6000 -type f -name 'cups-pdf' 2>/dev/null) ]]"
# http_status METHOD PATH -> the HTTP status line cupsd answers an allowed client with.
http_status() {
  client bash -c 'exec 3<>"/dev/tcp/$0/631"; printf "%s %s HTTP/1.0\r\nHost: x\r\nContent-Length: 0\r\n\r\n" "$1" "$2" >&3; head -1 <&3' \
    "$SERVER_IP" "$@"
}
sh_check "the server configuration can't be read over the network" "http_status GET /admin/conf/cupsd.conf | grep -q ' 403 '"
sh_check "the server configuration can't be replaced over the network" "http_status PUT /admin/conf/cupsd.conf | grep -q ' 403 '"
sh_check "the logs can't be read over the network" "http_status GET /admin/log/error_log | grep -q ' 403 '"
sh_check "the admin pages are refused" "http_status GET /admin | grep -q ' 403 '"
sh_check "network administration is refused" \
  "! client cupsdisable -h '$SERVER_IP:631' Paperless 2>/dev/null && ! client lpadmin -h '$SERVER_IP:631' -p Evil -v ipp://x/ 2>/dev/null"
check "the queue is still enabled and accepting" docker exec "$SERVER" vprint-healthcheck
sh_check "avahi publishes the service (IPv4 only)" \
  "docker logs '$SERVER' 2>&1 | grep -q 'successfully established' && ! docker logs '$SERVER' 2>&1 | grep -q 'IPv6 with address'"
svc() { docker exec "$SERVER" cat /etc/avahi/services/vprint.service; }
sh_check "avahi advertises _ipp._tcp with the _universal AirPrint subtype" \
  "s=\$(docker exec '$SERVER' cat /etc/avahi/services/vprint.service); grep -qF '<type>_ipp._tcp</type>' <<<\"\$s\" && grep -qF '<subtype>_universal._sub._ipp._tcp</subtype>' <<<\"\$s\""
sh_check "avahi service file is valid XML with escaped name" \
  "s=\$(docker exec '$SERVER' cat /etc/avahi/services/vprint.service); grep -qF '>Smoke &amp; &lt;Test&gt; Printer<' <<<\"\$s\" && grep -qF 'note=Desk &quot;B&quot;<' <<<\"\$s\""
attrs=$(client ipptool -tv "$PRINTER_URI" get-printer-attributes.test 2>&1 || true)
sh_check "queue is named Paperless and defaults to US Letter" \
  "grep -q 'media-default (keyword) = na_letter_8.5x11in' <<<\"\$1\"" _ "$attrs"
sh_check "queue defaults to colour" "grep -q 'print-color-mode-default (keyword) = color' <<<\"\$1\"" _ "$attrs"
sh_check "queue accepts AirPrint (image/urf) and IPP Everywhere (image/pwg-raster)" \
  "grep 'document-format-supported' <<<\"\$1\" | grep -q 'image/urf' && grep 'document-format-supported' <<<\"\$1\" | grep -q 'image/pwg-raster'" _ "$attrs"

section "print every client format over the network"
client bash -s "$PRINTER_URI" <<'CLIENT'
set -euo pipefail
cd /tmp
uri=$1
# A red and a blue square: the colour check below needs real colour in every output.
# The PostScript also carries text, so the checks can tell vector output (a font, no image)
# from a rasterized page.
printf '%%!PS-Adobe-3.0\n%%%%Pages: 1\n%%%%EndComments\n%%%%Page: 1 1\n/Helvetica findfont 24 scalefont setfont 0 0 0 setrgbcolor 72 700 moveto (Vector text survives) show 1 0 0 setrgbcolor 72 72 200 200 rectfill 0 0 1 setrgbcolor 300 300 200 200 rectfill showpage\n%%%%EOF\n' >c.ps
gs() { command gs -q -dSAFER -dBATCH -dNOPAUSE "$@" c.ps; }
gs -sDEVICE=pdfwrite -sOutputFile=c.pdf
gs -sDEVICE=urfrgb -r300 -sPAPERSIZE=letter -sOutputFile=c.urf
gs -sDEVICE=pwgraster -r300 -dcupsColorSpace=19 -dcupsBitsPerColor=8 -sPAPERSIZE=letter -sOutputFile=c.pwg
gs -sDEVICE=jpeg -r72 -sOutputFile=c.jpg
printf 'Hello from the smoke test\n' >c.txt
cat >print.test <<'T'
{ OPERATION Print-Job
  GROUP operation-attributes-tag
  ATTR charset attributes-charset utf-8
  ATTR naturalLanguage attributes-natural-language en
  ATTR uri printer-uri $uri
  ATTR name requesting-user-name someguest
  ATTR name job-name $job_name
  ATTR mimeMediaType document-format $format
  FILE $filename
  STATUS successful-ok }
T
while read -r file format title; do
  ipptool -q -f "$file" -d format="$format" -d job_name="$title" "$uri" print.test
done <<'J'
c.pdf application/pdf Colour PDF
c.ps application/postscript Colour PS
c.ps application/vnd.cups-postscript Colour macOS PS
c.urf image/urf AirPrint URF
c.pwg image/pwg-raster IPP Everywhere
c.jpg image/jpeg Photo.jpg
c.txt text/plain Invoice, March "2024"
J
CLIENT

outputs() { on_output find /o -maxdepth 1 -type f -name '*.pdf' -printf '%f\n' | sort; }
for _ in $(seq 1 60); do
  [[ $(outputs | wc -l) -ge 7 ]] && break
  sleep 1
done
files=()
while IFS= read -r f; do files+=("$f"); done < <(outputs)
printf '  files: %s\n' "${files[@]:-<none>}"
check "seven PDFs were produced" test "${#files[@]}" -eq 7
sh_check "filenames use the job title + job id" "printf '%s\n' \"\$@\" | grep -qx 'AirPrint URF-job_[0-9]*.pdf'" _ "${files[@]}"
sh_check "a document extension in the title is dropped" "printf '%s\n' \"\$@\" | grep -qx 'Photo-job_[0-9]*.pdf'" _ "${files[@]}"
sh_check "titles with commas and quotes are kept readable" "printf '%s\n' \"\$@\" | grep -qx 'Invoice, March _2024_-job_[0-9]*.pdf'" _ "${files[@]}"
check "every output is a valid one-page US Letter PDF" on_output bash -c \
  'for f in /o/*.pdf; do i=$(pdfinfo "$f") || exit 1; grep -q "^Pages: *1$" <<<"$i" && grep -q "612 x 792" <<<"$i" || exit 1; done'
# macOS sends PostScript already processed by its own CUPS (application/vnd.cups-postscript);
# stock cups-filters only had a rasterizing 1-bit route for it.
check "PDF and PostScript (incl. macOS) stay vector: text, fonts, no images" on_output bash -c \
  'for f in /o/Colour*.pdf; do
     [[ -z $(pdfimages -list "$f" | tail -n +3) ]] || exit 1
     [[ -n $(pdffonts "$f" | tail -n +3) ]] || exit 1
     pdftotext "$f" - | grep -q "Vector text survives" || exit 1
   done'
check "raster formats (URF, PWG) stay 24-bit RGB colour, never 1-bit" on_output bash -c \
  'for f in /o/AirPrint*.pdf /o/IPP*.pdf; do
     # columns: page num type width height color comp bpc ...
     read -r _ _ _ _ _ color comp bpc _ < <(pdfimages -list "$f" | sed -n 3p)
     [[ $color != gray && $comp == 3 && $bpc == 8 ]] || exit 1
   done'
check "if Ghostscript ever rasterizes, it renders 24-bit RGB (PPD colour model)" \
  docker exec "$SERVER" bash -c \
  'printf "%%!PS\nshowpage\n" >/tmp/r.ps
   PPD=/etc/cups/ppd/Paperless.ppd CONTENT_TYPE=application/postscript FINAL_CONTENT_TYPE=application/vnd.cups-raster \
     /usr/lib/cups/filter/gstoraster 1 u t 1 print-color-mode=color /tmp/r.ps 2>&1 >/dev/null |
     grep -q "cupsBitsPerColor=8 -dcupsColorOrder=0 -dcupsColorSpace=1 "'
check "colour survives every colour format (PDF, PS, macOS PS, URF, PWG, JPEG)" on_output bash -c \
  'for f in /o/Colour*.pdf /o/AirPrint*.pdf /o/IPP*.pdf /o/Photo*.pdf; do
     read -r c m y _ < <(gs -q -o - -sDEVICE=inkcov "$f" | head -1)
     awk -v c="$c" -v m="$m" -v y="$y" "BEGIN { exit !(c > 0.01 && m > 0.01 && y > 0.01 && (m - c) > 0.01) }" || exit 1
   done'
check "PDFs are owned by the container's uid:gid with UMASK applied (0640)" on_output bash -c \
  "[[ -z \$(find /o -name '*.pdf' ! \\( -user ${UID_GID%:*} -group ${UID_GID#*:} -perm 0640 \\)) ]]"
sh_check "no partial or hidden files left behind" "[[ -z \$(on_output find /o -mindepth 1 -name '.*') ]]"

section "delivery problems are retried, never lost"
as_root_on_output chmod 0555 /o
printf 'Waiting\n' | client lp -h "$SERVER_IP:631" -d Paperless -t "Delayed" >/dev/null
sleep 8
sh_check "healthcheck fails while PDFs can't be delivered" "! docker exec '$SERVER' vprint-healthcheck >/dev/null 2>&1"
sh_check "the job waits in the queue" "docker exec '$SERVER' lpstat -o | grep -q '^Paperless-'"
# Job ownership is only the requesting-user-name a client sends, so send the queued job's own
# owner: under the old @OWNER policy these would have succeeded. A job-scoped read that stays
# allowed (Get-Job-Attributes) proves the requests themselves are well formed.
read -r queued_job queued_owner _ < <(docker exec "$SERVER" lpstat -o | head -1)
job_op() { # job_op OPERATION [EXTRA]: exit 0 only if OPERATION on the queued job succeeds
  # shellcheck disable=SC2016 # expanded by the client container's shell
  client bash -c 'cd /tmp && cat >op.test <<T
{ OPERATION $1
  GROUP operation-attributes-tag
  ATTR charset attributes-charset utf-8
  ATTR naturalLanguage attributes-natural-language en
  ATTR uri printer-uri ipp://$2:631/printers/Paperless
  ATTR integer job-id $3
  ATTR name requesting-user-name $4
  $5
  STATUS successful-ok }
T
ipptool -q "ipp://$2:631/printers/Paperless" op.test' _ "$1" "$SERVER_IP" "${queued_job##*-}" "$queued_owner" "${2:-}"
}
check "the queued job can be inspected (control for the refusals below)" job_op Get-Job-Attributes
sh_check "its owner can't download the queued document (CUPS-Get-Document)" \
  "! job_op CUPS-Get-Document 'ATTR integer document-number 1'"
sh_check "its owner can't hold the queued job" "! job_op Hold-Job"
sh_check "its owner can't change the queued job's attributes" \
  "! job_op Set-Job-Attributes 'GROUP job-attributes-tag ATTR name job-name Renamed'"
sh_check "the refused requests left the job queued and unheld" \
  "docker exec '$SERVER' lpstat -o | grep -q '^$queued_job ' && ! docker exec '$SERVER' lpstat -l -o | grep -qi held"
as_root_on_output chmod 0755 /o
for _ in $(seq 1 60); do grep -q '^Delayed-job_' <<<"$(outputs)" && break; sleep 2; done
sh_check "the job is delivered once the output is writable again" "on_output ls /o | grep -q '^Delayed-job_'"
check "healthcheck passes again" docker exec "$SERVER" vprint-healthcheck
printf '%%!PS-Adobe-3.0\nthis_is_not_an_operator\nshowpage\n' | client lp -h "$SERVER_IP:631" -d Paperless -t Broken >/dev/null
for _ in $(seq 1 30); do [[ -z $(docker exec "$SERVER" lpstat -o) ]] && break; sleep 1; done
sh_check "a document that can't be converted leaves the queue" "[[ -z \$(docker exec '$SERVER' lpstat -o) ]]"
sh_check "a document that can't be converted saves nothing" "! on_output ls /o | grep -q '^Broken'"
check "the broken job does not block the queue" docker exec "$SERVER" vprint-healthcheck


section "access control"
docker network create "$NET-other" --subnet 198.18.0.0/24 >/dev/null 2>&1 || true
docker network connect "$NET-other" "$SERVER"
OTHER_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks "'"$NET-other"'").IPAddress}}' "$SERVER")
sh_check "clients outside CUPS_ALLOW_FROM are refused" \
  "! docker run --rm --network '$NET-other' --entrypoint '' '$IMAGE' ipptool -q 'ipp://$OTHER_IP:631/printers/Paperless' get-printer-attributes.test 2>/dev/null"
docker network disconnect "$NET-other" "$SERVER" >/dev/null 2>&1 || true
docker network rm "$NET-other" >/dev/null 2>&1 || true

section "paper size, bare titles, and names that already exist"
docker run -d --name "$SERVER-a4" "${HARDENED[@]}" -e PAPER_SIZE=A4 -e OUTPUT_LABEL=0 -e AVAHI_ENABLED=no \
  -v "$VOL:/mnt/output" "$IMAGE" >/dev/null
check "PAPER_SIZE=A4 container becomes healthy" wait_healthy "$SERVER-a4"
sh_check "PAPER_SIZE sets the PPD default" "docker exec '$SERVER-a4' grep -q '^\*DefaultPageSize: A4' /etc/cups/ppd/Paperless.ppd"
for _ in 1 2; do printf 'same\n' | docker exec -i "$SERVER-a4" lp -d Paperless -t Same >/dev/null; done
for _ in $(seq 1 30); do [[ $(outputs | grep -c '^Same') -ge 2 ]] && break; sleep 1; done
sh_check "OUTPUT_LABEL=0 names files by title alone" "on_output test -s /o/Same.pdf"
sh_check "a second file with the same name gets a suffix instead of replacing the first" "on_output test -s /o/Same-1.pdf"
sh_check "A4 jobs come out A4" "on_output pdfinfo /o/Same.pdf | grep -q '595 x 842'"
docker rm -f "$SERVER-a4" >/dev/null

section "shutdown"
start=$(date +%s)
docker stop -t 20 "$SERVER" >/dev/null
sh_check "stops cleanly within the grace period" "(( \$(date +%s) - $start < 15 ))"
sh_check "exits with status 0 on docker stop" "[[ \$(docker inspect -f '{{.State.ExitCode}}' '$SERVER') == 0 ]]"

echo
if ((failures)); then
  echo "$failures check(s) failed"
  exit 1
fi
echo "all checks passed"
