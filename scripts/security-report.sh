#!/usr/bin/env bash
#
# Rigorlytics recurring security report.
#
# Scans every surface, writes a dated report, appends counts to a history
# file, and compares against the previous run so a regression is visible
# rather than buried in output nobody reads.
#
# Run by a systemd timer (see security-report.timer). Exit codes:
#   0  no regression against the previous run
#   1  a scan failed to execute
#   2  counts increased since the previous run
#
# Exit 2 matters: a scan that cannot run and a scan that finds nothing
# both produce an empty report, and that ambiguity is how a stale result
# went unnoticed for six weeks here. Every scanner's exit status is
# recorded, and a scanner that did not run is reported as ERROR, never as
# zero findings.

set -uo pipefail

REPO="${REPO:-$HOME/rigorlytics}"
OUT="${OUT:-$REPO/compliance/reports}"
IMAGE="${IMAGE:-localhost/rigorlytics:dev}"
NS="${NS:-rigorlytics}"
TRIVY_IMG="docker.io/aquasec/trivy:latest"

# Keep the vulnerability database between runs. Without this, every run
# re-downloads ~140 MB and takes four minutes longer.
CACHE="$HOME/.cache/trivy"

# Retention. A 38 MB ARF per run fills a 17 GB disk in a season, and a
# full disk on this host evicts the entire application - that has already
# happened once.
KEEP_REPORTS=12
KEEP_EVIDENCE=2

STAMP="$(date -u +%Y-%m-%d)"
RUN="$OUT/$STAMP"
HISTORY="$OUT/history.csv"
mkdir -p "$RUN" "$CACHE"

podman_trivy() {
  podman run --rm --security-opt label=disable \
    -v "$REPO:/src:ro" -w /src \
    -v "$CACHE:/root/.cache/trivy" \
    "$@"
}

# ---------------------------------------------------------------- counts
# Parsed from Trivy's own summary lines rather than recomputed, so the
# report cannot disagree with the scanner it quotes.
sum_sev() {  # file, severity -> total across all targets
  grep -ao "Total: [0-9]* ([^)]*)" "$1" 2>/dev/null \
    | grep -o "$2: [0-9]*" | awk -F': ' '{s+=$2} END{print s+0}'
}

declare -A CRIT HIGH STATUS

scan() {  # name, logfile, command...
  local name="$1" log="$2"; shift 2
  echo "  $name ..."
  if "$@" > "$log" 2>&1; then STATUS[$name]="OK"; else
    # Trivy exits 1 on findings when --exit-code 1 is set, and also on
    # real errors. Distinguish them: an error log has no Total: line.
    if grep -qa "Total:" "$log"; then STATUS[$name]="OK"; else STATUS[$name]="ERROR"; fi
  fi
  CRIT[$name]=$(sum_sev "$log" CRITICAL)
  HIGH[$name]=$(sum_sev "$log" HIGH)
}

echo "Rigorlytics security report  $STAMP"
echo

# 1. Container image, scanned directly from the registry.
#
# This previously exported from containerd through a root wrapper with a
# NOPASSWD sudoers entry. Two things ended that arrangement. k3s sets
# discard_unpacked_layers=true, so a pulled image's compressed blobs are
# deleted after unpacking and `ctr images export` fails outright. And the
# wrapper hardcoded localhost/rigorlytics:dev, so after the 2026-12-14
# registry migration it reported OK while scanning an image nothing ran.
#
# The reference is now read from the live Deployment, so "scan what runs"
# holds by construction rather than by remembering to update a constant.
# Removing the wrapper also removed this host's only password-free path
# to root.
#
# This surface uses the host trivy rather than the container the other
# surfaces use: the container has neither the registry CA nor the /etc/hosts
# entry. The others should move to the host binary once Ansible pins it.
REF="$(kubectl get deployment rigorlytics-web -n "$NS" \
         -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"

if [ -n "$REF" ]; then
  # Credentials from a root-owned file readable by this account, so a
  # manual run and a timer run behave identically and nothing sensitive
  # reaches a command line or the process table.
  if [ -r /etc/rigorlytics/registry.env ]; then
    . /etc/rigorlytics/registry.env
    export TRIVY_USERNAME TRIVY_PASSWORD
  fi
  printf '%s\n' "$REF" > "$RUN/image-ref.txt"
  scan image "$RUN/image.txt" \
    trivy image --severity HIGH,CRITICAL --ignore-unfixed "$REF"
else
  STATUS[image]="ERROR"; CRIT[image]=0; HIGH[image]=0
  echo "no image reference in deployment - image NOT scanned" > "$RUN/image.txt"
fi

# 2. Infrastructure as code: Dockerfile, Kubernetes manifests, Terraform.
scan iac "$RUN/iac.txt" \
  podman_trivy "$TRIVY_IMG" config \
    --severity MEDIUM,HIGH,CRITICAL \
    --skip-dirs venv,.venv,compliance \
    --config-data trivy-data \
    --ignorefile .trivyignore.yaml .

# 3. Secrets, across the full working tree.
scan secrets "$RUN/secrets.txt" \
  podman_trivy "$TRIVY_IMG" fs --scanners secret \
    --severity MEDIUM,HIGH,CRITICAL \
    --skip-dirs venv,.venv,compliance,.git .

# 4. The live cluster - the only view that sees objects however they were
#    created, by Terraform, by kubectl, or by hand at 2am.
scan cluster "$RUN/cluster.txt" \
  podman run --rm --security-opt label=disable --network host \
    -v "$REPO:/src:ro" -w /src \
    -v "$HOME/.kube:/root/.kube:ro" \
    -v "$CACHE:/root/.cache/trivy" "$TRIVY_IMG" \
    k8s --include-namespaces "$NS" --report summary \
    --severity HIGH,CRITICAL --disable-node-collector \
    --ignorefile .trivyignore.yaml

# 5. The host's own packages. The container image is scanned above, but
#    the machine underneath runs its own RPMs - openssl, glibc, sudo, the
#    kernel - and nothing else in this report looks at them. Mounted
#    read-only; Trivy reads the RPM database and package metadata.
scan host "$RUN/host.txt" \
  podman run --rm --security-opt label=disable \
    -v /:/host:ro -v "$CACHE:/root/.cache/trivy" "$TRIVY_IMG" \
    rootfs --severity HIGH,CRITICAL --ignore-unfixed \
    --skip-dirs /host/proc,/host/sys,/host/dev,/host/run,/host/var/lib/containers,/host/var/lib/rancher,/host/home \
    /host

# 6. Terraform policy, second engine. Different rule set, different
#    findings; neither tool is a superset of the other.
if command -v checkov >/dev/null 2>&1; then
  checkov -d "$REPO/terraform" --framework terraform --compact --quiet \
    > "$RUN/checkov.txt" 2>&1
  CK=$?
  # checkov exits 0 with nothing failing and 1 when checks fail. Any other
  # code is a real error. The exit status alone is not enough, though - a
  # crash partway through can still exit 1 - so the summary line must be
  # present too. Without both, this surface is UNSCANNED rather than clean,
  # and saying so is the entire point of the ERROR state.
  #
  # Before this, STATUS was set to OK unconditionally. checkov was the one
  # surface with no exit-status gate: a crash reported zero findings and
  # was invisible to both the ERRORS count and the exit code.
  if { [ "$CK" -eq 0 ] || [ "$CK" -eq 1 ]; } \
     && grep -qa "Failed checks: [0-9]" "$RUN/checkov.txt"; then
    STATUS[checkov]="OK"
    HIGH[checkov]=$(grep -o "Failed checks: [0-9]*" "$RUN/checkov.txt" \
                    | awk '{print $3}' | head -1)
    HIGH[checkov]=${HIGH[checkov]:-0}
  else
    STATUS[checkov]="ERROR"; HIGH[checkov]=0
  fi
  CRIT[checkov]=0
else
  STATUS[checkov]="ERROR"; HIGH[checkov]=0; CRIT[checkov]=0
fi

# ------------------------------------------------------------- history
TOTC=0; TOTH=0; ERRORS=0
for k in image host iac secrets cluster checkov; do
  TOTC=$(( TOTC + ${CRIT[$k]:-0} ))
  TOTH=$(( TOTH + ${HIGH[$k]:-0} ))
  [ "${STATUS[$k]}" = "ERROR" ] && ERRORS=$(( ERRORS + 1 ))
done

[ -f "$HISTORY" ] || echo "date,critical,high,errors,image_high,host,iac,secrets,cluster,checkov" > "$HISTORY"
PREV=$(tail -1 "$HISTORY" | cut -d, -f2,3)
echo "$STAMP,$TOTC,$TOTH,$ERRORS,${HIGH[image]:-0},${HIGH[host]:-0},${HIGH[iac]:-0},${HIGH[secrets]:-0},${HIGH[cluster]:-0},${HIGH[checkov]:-0}" >> "$HISTORY"

# ------------------------------------------------------- prometheus
# Scan results as metrics, via node-exporter's textfile collector.
# Without this the counts sit in a directory nobody watches, and a
# scanner that stopped running three weeks ago looks exactly like one
# that keeps finding nothing. The timestamp below is what tells those
# apart, and it is the metric most worth alerting on.
#
# node-exporter reads every *.prom in this directory on each scrape and
# may read one mid-write, so the file is built under a dotted temporary
# name - which does not match *.prom - and moved into place. A rename is
# atomic; a write is not.
TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}"
if [ -w "$TEXTFILE_DIR" ]; then
  PROM_TMP="$TEXTFILE_DIR/.rigorlytics_security.$$"
  {
    echo "# HELP rigorlytics_security_findings Findings from the most recent scan, by surface and severity."
    echo "# TYPE rigorlytics_security_findings gauge"
    for k in image host iac secrets cluster checkov; do
      printf 'rigorlytics_security_findings{surface="%s",severity="critical"} %s\n' "$k" "${CRIT[$k]:-0}"
      printf 'rigorlytics_security_findings{surface="%s",severity="high"} %s\n' "$k" "${HIGH[$k]:-0}"
    done
    echo "# HELP rigorlytics_security_scan_ok Whether the surface actually scanned: 1 yes, 0 did not run."
    echo "# TYPE rigorlytics_security_scan_ok gauge"
    for k in image host iac secrets cluster checkov; do
      if [ "${STATUS[$k]}" = "OK" ]; then SOK=1; else SOK=0; fi
      printf 'rigorlytics_security_scan_ok{surface="%s"} %s\n' "$k" "$SOK"
    done
    echo "# HELP rigorlytics_security_scan_timestamp_seconds Unix time the last scan completed."
    echo "# TYPE rigorlytics_security_scan_timestamp_seconds gauge"
    printf 'rigorlytics_security_scan_timestamp_seconds %s\n' "$(date +%s)"
  } > "$PROM_TMP" && mv -f "$PROM_TMP" "$TEXTFILE_DIR/rigorlytics_security.prom"
else
  echo "WARNING: $TEXTFILE_DIR not writable - metrics NOT published" >&2
fi

# -------------------------------------------------------------- report
{
  echo "# Security report - $STAMP"
  echo
  echo "| Surface | Status | CRITICAL | HIGH |"
  echo "| --- | --- | --- | --- |"
  for k in image host iac secrets cluster checkov; do
    printf "| %s | %s | %s | %s |\n" "$k" "${STATUS[$k]}" "${CRIT[$k]:-0}" "${HIGH[$k]:-0}"
  done
  echo
  echo "**Total: $TOTC critical, $TOTH high.**"
  [ "$ERRORS" -gt 0 ] && echo && echo "> $ERRORS scanner(s) failed to execute. Those surfaces are UNSCANNED, not clean."
  echo
  echo "## Trend"
  echo '```'
  tail -9 "$HISTORY"
  echo '```'
  echo
  echo "Evidence: \`$RUN\`"
} > "$RUN/summary.md"

cat "$RUN/summary.md"

# -------------------------------------------------------------- html
# A browsable view of the same evidence, built from the files already
# written rather than by scanning again. Progress-bar lines from the
# database download are stripped; they are noise in a browser.
html_escape() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }

{
  echo '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">'
  echo "<title>Rigorlytics security report $STAMP</title>"
  echo '<style>
body{font:14px/1.55 -apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;max-width:1400px;margin:2rem auto;padding:0 1.5rem;color:#1b1b1b}
h1{font-size:1.5rem;margin-bottom:.25rem}
h2{margin-top:2.5rem;border-bottom:1px solid #ddd;padding-bottom:.3rem;font-size:1.15rem}
table{border-collapse:collapse;margin:1rem 0}
td,th{border:1px solid #ccc;padding:.35rem .8rem;text-align:left}
th{background:#f5f5f5}
pre{background:#fafafa;border:1px solid #e3e3e3;padding:1rem;overflow-x:auto;font-size:12px;line-height:1.35}
.ERROR{color:#b00020;font-weight:600}
.OK{color:#0a7a2f;font-weight:600}
a{color:#0b5fa5}
</style></head><body>'
  echo "<h1>Rigorlytics security report</h1>"
  echo "<p>$STAMP</p>"
  echo "<p><strong>$TOTC critical, $TOTH high.</strong></p>"
  if [ "$ERRORS" -gt 0 ]; then
    echo "<p class=\"ERROR\">$ERRORS scanner(s) did not run. Those surfaces are UNSCANNED, not clean.</p>"
  fi
  echo '<table><tr><th>Surface</th><th>Status</th><th>CRITICAL</th><th>HIGH</th></tr>'
  for k in image host iac secrets cluster checkov; do
    printf '<tr><td><a href="#%s">%s</a></td><td class="%s">%s</td><td>%s</td><td>%s</td></tr>\n' \
      "$k" "$k" "${STATUS[$k]}" "${STATUS[$k]}" "${CRIT[$k]:-0}" "${HIGH[$k]:-0}"
  done
  echo '</table>'
  echo '<h2>Trend</h2><pre>'
  tail -9 "$HISTORY" | html_escape
  echo '</pre>'
  for k in image host iac secrets cluster checkov; do
    echo "<h2 id=\"$k\">$k</h2><pre>"
    grep -av 'p/s' "$RUN/$k.txt" 2>/dev/null | html_escape
    echo '</pre>'
  done
  echo "<p>Evidence: <code>$RUN</code></p>"
  echo '</body></html>'
} > "$RUN/index.html"

ln -sfn "$RUN" "$OUT/latest"

# ----------------------------------------------------------- retention
ls -1d "$OUT"/20* 2>/dev/null | sort | head -n -"$KEEP_REPORTS" | xargs -r rm -rf
ls -1d "$OUT"/20* 2>/dev/null | sort | head -n -"$KEEP_EVIDENCE" \
  | xargs -r -I{} find {} \( -name '*.xml' -o -name '*.html' \) -delete 2>/dev/null

# -------------------------------------------------------------- verdict
if [ "$ERRORS" -gt 0 ]; then
  echo; echo "EXIT 1: a scanner did not run."; exit 1
fi
PC=$(echo "$PREV" | cut -d, -f1); PH=$(echo "$PREV" | cut -d, -f2)
if [ -n "${PC:-}" ] && [ -n "${PH:-}" ] 2>/dev/null; then
  if [ "$TOTC" -gt "$PC" ] 2>/dev/null || [ "$TOTH" -gt "$PH" ] 2>/dev/null; then
    echo; echo "EXIT 2: findings increased since the previous run ($PC/$PH -> $TOTC/$TOTH)."
    exit 2
  fi
fi
echo; echo "No regression against the previous run."
exit 0
