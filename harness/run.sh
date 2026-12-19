#!/usr/bin/env bash
# =============================================================================
#  EuConform-Proxmox Mock-Harness (kein Proxmox-Host nötig)
#  Testet install/euconform.sh End-to-End gegen gemockte Proxmox-Befehle
#  (pct/pvesh/pveam/pvesm/qm/curl). Der Installer läuft ECHT; nur die
#  Host-Kommandos und die Container-Innenseite werden aufgezeichnet/emuliert.
#
#  Aufruf: bash harness/run.sh
# =============================================================================
set -uo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HARNESS_DIR")"
INSTALLER="$REPO/install/euconform.sh"
SERVICE_FILE="$REPO/deploy/euconform.service"
FAKEBIN="$HARNESS_DIR/fakebin"

[[ -f "$INSTALLER" ]] || { echo "Installer nicht gefunden: $INSTALLER"; exit 1; }

# Root-Prüfung des Installers: in User-Namespace auf root mappen.
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  exec unshare -r -- bash "$0" "$@"
fi

export PATH="$FAKEBIN:$PATH"

WORK="$(mktemp -d /tmp/euconform-harness.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
N=0
CASE=""
OUT=""
RC=0

pass() { PASS=$((PASS + 1)); echo "  ✔ $CASE – $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  ✘ $CASE – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

assert_exit() {
  if [[ "$RC" == "$1" ]]; then pass "exit=$RC"; else fail "exit=$RC, erwartet $1"; fi
}
assert_out() {
  if grep -qF -- "$1" <<< "$OUT"; then pass "$2"; else fail "$2 (Ausgabe enthält nicht: $1)"; fi
}
assert_not_out() {
  if grep -qF -- "$1" <<< "$OUT"; then fail "$2 (Ausgabe enthält unerwartet: $1)"; else pass "$2"; fi
}
assert_log() {
  local file=$1 needle=$2 msg=$3
  if [[ -f "$file" ]] && grep -qF -- "$needle" "$file"; then pass "$msg"; else fail "$msg (fehlt: $needle)"; fi
}
assert_no_log() {
  local file=$1 needle=$2 msg=$3
  if [[ -f "$file" ]] && grep -qF -- "$needle" "$file"; then fail "$msg (unerwartet: $needle)"; else pass "$msg"; fi
}
assert_file() {
  if [[ -f "$1" ]]; then pass "$2"; else fail "$2 (Datei fehlt: $1)"; fi
}
assert_no_file() {
  if [[ -f "$1" ]]; then fail "$2 (Datei existiert noch: $1)"; else pass "$2"; fi
}
assert_files_equal() {
  if diff -q "$1" "$2" >/dev/null 2>&1; then pass "$3"; else fail "$3" "$(diff -u "$1" "$2" | head -10)"; fi
}

new_case() {
  N=$((N + 1))
  CASE="$(printf '%02d' "$N") $1"
  export HARNESS_STATE="$WORK/case-$N"
  mkdir -p "$HARNESS_STATE"
  export HARNESS_CT_IP="10.120.5.42"
  export HARNESS_NEXT_ID="200"
  export HARNESS_ONLY_DIR="0"
  export HARNESS_ONLY_12="0"
  export HARNESS_HEALTH_FAIL="0"
  export HARNESS_ARCH="amd64"
  export VERIFY_SERVICE_TRIES="1"
  export VERIFY_HTTP_TRIES="1"
  unset HARNESS_QM_OCCUPIED CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY STORAGE PORT VERSION CT_PASSWORD 2>/dev/null || true
}

run() {
  OUT=$(bash "$INSTALLER" "$@" </dev/null 2>&1)
  RC=$?
  printf '%s' "$OUT" > "$HARNESS_STATE/output.txt"
}

run_in() { # <stdin-text> [args...]
  local input=$1
  shift
  OUT=$(printf '%b' "$input" | bash "$INSTALLER" "$@" 2>&1)
  RC=$?
  printf '%s' "$OUT" > "$HARNESS_STATE/output.txt"
}

run_bashc() { # echte bash -c "$(wget ...)"-Argumentübergabe an $0
  OUT=$(bash -c "$(cat "$INSTALLER")" "$@" 2>&1)
  RC=$?
  printf '%s' "$OUT" > "$HARNESS_STATE/output.txt"
}

seed_ct() { # <id> <hostname> [status]
  local id=$1 host=$2 status=${3:-running}
  mkdir -p "$HARNESS_STATE/cts/$id"
  printf '%s\n' "$host" > "$HARNESS_STATE/cts/$id/hostname"
  printf '%s\n' "$status" > "$HARNESS_STATE/cts/$id/status"
  printf 'local-lvm:vm-%s-disk-0\n' "$id" > "$HARNESS_STATE/cts/$id/rootfs_path"
}

seed_conf() { # <id> <port> <ref>
  local id=$1 port=$2 ref=$3
  mkdir -p "$HARNESS_STATE/cts/$id/rootfs/etc/euconform"
  printf 'APP_PORT=%s\nREPO_REF=%s\n' "$port" "$ref" \
    > "$HARNESS_STATE/cts/$id/rootfs/etc/euconform/install.conf"
}

seed_active() { touch "$HARNESS_STATE/cts/$1/service_active"; }

ct_exec_log() { echo "$HARNESS_STATE/cts/$1/exec.log"; }

# =============================================================================
# Cases
# =============================================================================

new_case "help"
run --help
assert_exit 0
assert_out "EuConform-Installer für Proxmox VE" "Hilfe zeigt Titel"
assert_out "--non-interactive" "Hilfe zeigt Optionen"
assert_out "--version REF" "Hilfe zeigt Version-Pin"
assert_out "Umgebungsvariablen" "Hilfe zeigt Env-Variablen"

new_case "unknown-option"
run --gibtsnicht
assert_exit 1
assert_out "Unbekannte Option: --gibtsnicht" "unbekannte Option abgelehnt"

new_case "invalid-port"
run --non-interactive --port 80
assert_exit 1
assert_out "zwischen 1024 und 65535" "Port <1024 abgelehnt"

new_case "invalid-ctid"
run --non-interactive --id abc
assert_exit 1
assert_out "Container-ID muss numerisch" "nicht-numerische CTID abgelehnt"

new_case "invalid-static-ip"
run --non-interactive --id 201 --ip 999.1.1.1/24
assert_exit 1
assert_out "kein gültiges IPv4-CIDR" "ungültige CIDR abgelehnt"

new_case "fresh-install-defaults"
export CT_PASSWORD="TestPass123"
run --non-interactive
unset CT_PASSWORD
assert_exit 0
assert_out "EuConform wurde erfolgreich installiert." "Erfolgsmeldung"
assert_out "http://10.120.5.42:3001/" "Summary zeigt URL"
assert_out "CTID      : 200 (Hostname: euconform)" "Summary zeigt CTID/Hostname"
assert_out "Root-PW   : TestPass123" "Summary zeigt Root-PW"
assert_out "Version   : abc1234 (Git-Ref: main)" "Summary zeigt Git-Version"
assert_out "Update    : bash -c" "Summary zeigt Update-Kommando"
assert_out "Hinweis   : technische Orientierung, keine Rechtsberatung" "Disclaimer in Summary"

assert_log "$HARNESS_STATE/pveam-calls.log" "download local debian-13-standard_13.6-1_amd64.tar.zst" "Debian-13-Template gewählt + geladen"
assert_log "$HARNESS_STATE/pct-calls.log" "create 200 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst" "pct create mit Template-VolID"
assert_log "$HARNESS_STATE/pct-calls.log" "--hostname euconform" "CT heißt euconform"
assert_log "$HARNESS_STATE/pct-calls.log" "--cores 2" "Default 2 vCPU"
assert_log "$HARNESS_STATE/pct-calls.log" "--memory 4096" "Default 4096 MB RAM"
assert_log "$HARNESS_STATE/pct-calls.log" "--swap 2048" "Default 2048 MB Swap"
assert_log "$HARNESS_STATE/pct-calls.log" "--rootfs local-lvm:10" "Default 10 GB auf Thin-Pool"
assert_log "$HARNESS_STATE/pct-calls.log" "--net0 name=eth0,bridge=vmbr0,ip=dhcp" "DHCP an vmbr0"
assert_log "$HARNESS_STATE/pct-calls.log" "--unprivileged 1" "unprivileged Default"
assert_log "$HARNESS_STATE/pct-calls.log" "--features nesting=1,keyctl=1" "Features gesetzt"
assert_log "$HARNESS_STATE/pct-calls.log" "--onboot 1" "onboot=1"
assert_log "$HARNESS_STATE/pct-calls.log" "--start 1" "Container startet"
assert_log "$HARNESS_STATE/pct-calls.log" "--password TestPass123" "Passwort übergeben"
assert_log "$HARNESS_STATE/pvesh-calls.log" "get /cluster/nextid" "nächste freie ID via pvesh"

local_log="$(ct_exec_log 200)"
assert_log "$local_log" "apt-get install -y -qq ca-certificates curl gnupg git" "Basis-Pakete installiert"
assert_log "$local_log" "setup_24.x" "NodeSource Node 24"
assert_log "$local_log" "apt-get install -y -qq nodejs" "nodejs installiert"
assert_log "$local_log" "npm install --global --silent pnpm@10.19.0" "pnpm 10.19.0 installiert"
assert_log "$local_log" "useradd --system --create-home --home-dir '/var/lib/euconform' --shell /usr/sbin/nologin 'euconform'" "Dienstuser angelegt"
assert_log "$local_log" "git clone --depth 1 --branch 'main' 'https://github.com/Hiepler/EuConform.git' '/opt/euconform'" "Upstream geklont"
assert_log "$local_log" "pnpm install --frozen-lockfile" "pnpm install"
assert_log "$local_log" "pnpm --filter @euconform/web... build" "Next.js-Web-Build"
assert_log "$local_log" "systemctl enable euconform" "Service enabled"
assert_log "$local_log" "systemctl restart euconform" "Service gestartet"
assert_log "$HARNESS_STATE/curl-calls.log" "http://10.120.5.42:3001/" "HTTP-Check auf /"

assert_files_equal "$SERVICE_FILE" "$HARNESS_STATE/cts/200/rootfs/etc/systemd/system/euconform.service" "systemd-Unit entspricht deploy/euconform.service"
assert_file "$HARNESS_STATE/cts/200/rootfs/etc/euconform/install.conf" "install.conf geschrieben"
assert_log "$HARNESS_STATE/cts/200/rootfs/etc/euconform/install.conf" "APP_PORT=3001" "install.conf: Port"
assert_log "$HARNESS_STATE/cts/200/rootfs/etc/euconform/install.conf" "REPO_REF=main" "install.conf: Ref"

new_case "custom-install"
export HARNESS_CT_IP="10.0.0.50"
run --non-interactive --id 222 --cores 4 --memory 8192 --swap 4096 --rootfs 16 \
  --port 8080 --ip 10.0.0.50/24 --gateway 10.0.0.1 --version v1.2.3 --password CustomPw123
assert_exit 0
assert_out "http://10.0.0.50:8080/" "Summary zeigt statische IP + Port"
assert_out "Root-PW   : CustomPw123" "eigenes Passwort in Summary"
assert_out "Version   : abc1234 (Git-Ref: v1.2.3)" "Summary zeigt gepinnten Ref"
assert_log "$HARNESS_STATE/pct-calls.log" "create 222" "eigene CTID"
assert_log "$HARNESS_STATE/pct-calls.log" "--cores 4" "4 vCPU"
assert_log "$HARNESS_STATE/pct-calls.log" "--memory 8192" "8192 MB RAM"
assert_log "$HARNESS_STATE/pct-calls.log" "--swap 4096" "4096 MB Swap"
assert_log "$HARNESS_STATE/pct-calls.log" "--rootfs local-lvm:16" "16 GB Disk"
assert_log "$HARNESS_STATE/pct-calls.log" "--net0 name=eth0,bridge=vmbr0,ip=10.0.0.50/24,gw=10.0.0.1" "statische IP + Gateway"
assert_log "$HARNESS_STATE/pct-calls.log" "--password CustomPw123" "Passwort-Flag"
assert_log "$(ct_exec_log 222)" "git clone --depth 1 --branch 'v1.2.3' 'https://github.com/Hiepler/EuConform.git' '/opt/euconform'" "Ref v1.2.3 geklont"
assert_log "$HARNESS_STATE/cts/222/rootfs/etc/euconform/install.conf" "APP_PORT=8080" "install.conf Port 8080"
assert_log "$HARNESS_STATE/cts/222/rootfs/etc/euconform/install.conf" "REPO_REF=v1.2.3" "install.conf Ref v1.2.3"
assert_log "$HARNESS_STATE/cts/222/rootfs/etc/systemd/system/euconform.service" "Environment=PORT=8080" "Unit: Environment PORT"
assert_log "$HARNESS_STATE/cts/222/rootfs/etc/systemd/system/euconform.service" "next start -H 0.0.0.0 -p 8080" "Unit: next start Port 8080"
assert_log "$HARNESS_STATE/curl-calls.log" "http://10.0.0.50:8080/" "Health-Check mit statischer IP/Port"

new_case "storage-template-fallback"
export HARNESS_ONLY_DIR="1" HARNESS_ONLY_12="1"
run --non-interactive --id 230
assert_exit 0
assert_out "Kein Thin-Pool verfügbar" "Warnung bei dir-Storage"
assert_log "$HARNESS_STATE/pct-calls.log" "--rootfs local:10" "Fallback-Storage local"
assert_log "$HARNESS_STATE/pveam-calls.log" "download local debian-12-standard_12.12-1_amd64.tar.zst" "Fallback auf Debian 12"

new_case "storage-explicit"
run --non-interactive --id 231 --storage local
assert_exit 0
assert_log "$HARNESS_STATE/pct-calls.log" "--rootfs local:10" "expliziter Storage local"

new_case "storage-bogus"
run --non-interactive --id 232 --storage gibtsnicht
assert_exit 1
assert_out "existiert nicht oder unterstützt kein rootdir" "unbekannter Storage abgelehnt"

new_case "occupied-id-other-ct"
seed_ct 205 "andere-app" running
run --non-interactive --id 205
assert_exit 1
assert_out "ID 205 ist bereits belegt" "belegte ID erkannt"
assert_no_log "$HARNESS_STATE/pct-calls.log" "create 205" "kein pct create bei belegter ID"

new_case "occupied-id-vm"
export HARNESS_QM_OCCUPIED="235"
run --non-interactive --id 235
assert_exit 1
assert_out "ID 235 ist bereits belegt" "belegte VM-ID erkannt"

new_case "existing-refuses-noninteractive"
seed_ct 206 euconform running
run --non-interactive --id 206
assert_exit 1
assert_out "existiert bereits – Update mit --update --id 206" "Hinweis auf --update"
assert_no_log "$HARNESS_STATE/pct-calls.log" "create 206" "kein create trotz existierendem CT"

new_case "update-by-id"
seed_ct 206 euconform running
seed_conf 206 3001 main
seed_active 206
run --update --id 206 --non-interactive
assert_exit 0
assert_out "EuConform wurde erfolgreich aktualisiert." "Update-Erfolgsmeldung"
assert_out "http://10.120.5.42:3001/" "Summary zeigt URL"
local_log="$(ct_exec_log 206)"
assert_log "$local_log" 'git fetch --depth 1 origin "$TARGET_REF"' "git fetch mit Ref"
assert_log "$local_log" "TARGET_REF=main" "gespeicherter Ref main verwendet"
assert_log "$local_log" "git checkout -f FETCH_HEAD" "Checkout auf neuen Stand"
assert_log "$local_log" "pnpm install --frozen-lockfile" "Abhängigkeiten neu installiert"
assert_log "$local_log" "pnpm --filter @euconform/web... build" "Web neu gebaut"
assert_log "$local_log" "systemctl restart euconform" "Service neu gestartet"
assert_no_log "$HARNESS_STATE/pct-calls.log" "create 206" "kein pct create beim Update"

new_case "update-version-and-port"
seed_ct 206 euconform running
seed_conf 206 3001 main
seed_active 206
run --update --id 206 --non-interactive --version v2.0.0 --port 9090
assert_exit 0
assert_log "$(ct_exec_log 206)" "TARGET_REF=v2.0.0" "Ref-Override an Build übergeben"
assert_log "$HARNESS_STATE/cts/206/rootfs/etc/euconform/install.conf" "APP_PORT=9090" "Port in install.conf aktualisiert"
assert_log "$HARNESS_STATE/cts/206/rootfs/etc/euconform/install.conf" "REPO_REF=v2.0.0" "Ref in install.conf aktualisiert"
assert_log "$HARNESS_STATE/cts/206/rootfs/etc/systemd/system/euconform.service" "next start -H 0.0.0.0 -p 9090" "Unit auf neuen Port aktualisiert"
assert_log "$HARNESS_STATE/curl-calls.log" "http://10.120.5.42:9090/" "Health-Check auf neuem Port"

new_case "update-finds-hostname"
seed_ct 207 euconform running
seed_conf 207 3001 main
seed_active 207
run --update --non-interactive
assert_exit 0
assert_out "CTID      : 207" "CT per Hostname gefunden"

new_case "update-stopped-starts"
seed_ct 208 euconform stopped
seed_conf 208 3001 main
seed_active 208
run --update --id 208 --non-interactive
assert_exit 0
assert_log "$HARNESS_STATE/pct-calls.log" "start 208" "gestoppter CT wird gestartet"

new_case "status-running"
seed_ct 206 euconform running
seed_conf 206 3001 main
seed_active 206
run --status --id 206
assert_exit 0
assert_out "EuConform – Status" "Status-Header"
assert_out "Container : 206 (euconform)" "CTID + Hostname"
assert_out "Zustand   : running" "Zustand running"
assert_out "URL       : http://10.120.5.42:3001/" "URL"
assert_out "Service   : active" "Service active"
assert_out "HTTP /    : 200" "HTTP 200"
assert_out "Version   : abc1234 (Git-Ref: main)" "Version + Ref"

new_case "status-by-hostname"
seed_ct 206 euconform running
seed_conf 206 3001 main
seed_active 206
run --status
assert_exit 0
assert_out "Container : 206 (euconform)" "Status per Hostname gefunden"

new_case "status-missing"
run --status
assert_exit 1
assert_out "Keine EuConform-Installation gefunden" "fehlende Installation gemeldet"

new_case "uninstall"
seed_ct 209 euconform running
run --uninstall --id 209 --non-interactive
assert_exit 1
assert_out "Zum Löschen --yes angeben" "ohne --yes abgelehnt"
assert_file "$HARNESS_STATE/cts/209/status" "CT nach Ablehnung noch da"
run --uninstall --id 209 --non-interactive --yes
assert_exit 0
assert_out "Container 209 gelöscht." "Löschung gemeldet"
assert_no_file "$HARNESS_STATE/cts/209/hostname" "CT-State entfernt"
assert_log "$HARNESS_STATE/pct-calls.log" "destroy 209 --purge" "pct destroy --purge"

new_case "uninstall-other-ct-refused"
seed_ct 210 andere-app running
run --uninstall --id 210 --yes --non-interactive
assert_exit 1
assert_out "ist nicht EuConform" "fremder Container nicht gelöscht"
assert_file "$HARNESS_STATE/cts/210/status" "fremder CT unangetastet"

new_case "health-check-fails"
export HARNESS_HEALTH_FAIL="1"
run --non-interactive --id 240 --password X
assert_exit 1
assert_out "Web-UI antwortet nicht auf Port 3001 (HTTP 000)" "HTTP-Fehler gemeldet"
assert_out "==================== FEHLER" "Fehlerkette ausgegeben"
assert_out "systemctl status euconform" "Diagnose: systemctl status"
assert_out "journalctl -u euconform" "Diagnose: journalctl"

new_case "bash-c-dollar0-options"
seed_ct 206 euconform running
seed_conf 206 3001 main
seed_active 206
run_bashc --status --id 206
assert_exit 0
assert_out "Container : 206 (euconform)" "Optionen hinter bash -c landen als \$0 und werden verarbeitet"

new_case "interactive-fresh-install"
run_in '\n\n\n\n\n\n\n\n' --id 250
assert_exit 0
assert_log "$HARNESS_STATE/pct-calls.log" "create 250" "interaktive Defaults legen CT 250 an"
assert_out "Root-PW   :" "generiertes Passwort angezeigt"
assert_out "EuConform wurde erfolgreich installiert." "interaktive Installation erfolgreich"

new_case "interactive-existing-update"
seed_ct 206 euconform running
seed_conf 206 3001 main
seed_active 206
run_in 'j\n' --id 206
assert_exit 0
assert_no_log "$HARNESS_STATE/pct-calls.log" "create 206" "kein Neuanlegen bei existierendem CT"
assert_out "EuConform wurde erfolgreich aktualisiert." "Update nach Bestätigung ausgeführt"

# =============================================================================
echo
echo "=================================================="
echo "Ergebnis: ${PASS} bestanden, ${FAIL} fehlgeschlagen (${N} Cases)"
echo "=================================================="
[[ "$FAIL" -eq 0 ]]
