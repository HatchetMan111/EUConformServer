#!/usr/bin/env bash
# =============================================================================
#  EuConform – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/EuConform-Proxmox
#
#  Erstellt einen unprivilegierten LXC-Container (Debian 13/12) und installiert
#  darin EuConform (https://github.com/Hiepler/EuConform, MIT/EUPL-1.2): ein
#  Open-Source-Toolkit für EU-AI-Act-Compliance – Risikoklassifizierung nach
#  Art. 5/6/Annex III, Prüfung von Bias-Evidenz-Artefakten, Evidence-Format.
#  Die Web-App (Next.js 16) läuft komplett clientseitig im Browser: kein Login,
#  keine Datenbank, kein Tracking, keine externen Fonts.
#
#  Architektur im Container: Git-Checkout aus Upstream, Build mit pnpm/Turbo
#  (Node.js 24 + pnpm 10.19.0, exakt die Upstream-CI-Version), Auslieferung mit
#  `next start` als systemd-Service unter dem Systemuser `euconform` auf
#  Port 3001. KEIN Docker. Bias-Messung per transformers.js ist Upstream nur
#  CLI-Funktion und nicht Teil dieser Web-Instanz.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/EuConform-Proxmox/main/install/euconform.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 214 --memory 4096 --port 3001
#
#  Update / Deinstall / Status / Debug:
#    ... " --update        |  ... " --uninstall  |  ... " --status  |  ... " --debug
# =============================================================================

set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="EuConform"
APP_SLUG="euconform"
UPSTREAM_OWNER="Hiepler"
UPSTREAM_REPO="EuConform"
REPO_URL="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}.git"
REPO_BRANCH="main"
REPO_REF="${VERSION:-$REPO_BRANCH}"
REF_SET=false
[[ -n "${VERSION:-}" ]] && REF_SET=true
NODE_MAJOR="24"
PNPM_VERSION="10.19.0"
INSTALL_DIR="/opt/${APP_SLUG}"
APP_HOME="/var/lib/${APP_SLUG}"
CONF_DIR="/etc/${APP_SLUG}"
CONF_FILE="${CONF_DIR}/install.conf"
SERVICE_NAME="${APP_SLUG}"
APP_USER="${APP_SLUG}"
WEB_SUBDIR="apps/web"
HEALTH_PATH="/"                  # Upstream hat keinen /health-Endpunkt; "/" liefert 200

ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/EuConform-Proxmox/main/install/euconform.sh)"'

# Container
CT_ID="${CTID:-}"                # leer = automatisch (nächste freie ID)
CT_HOSTNAME="euconform"
CT_STORAGE="${STORAGE:-}"        # leer = automatisch (Thin-Pool bevorzugt)
CT_ROOTFS="${DISK:-10}"          # GB – node_modules ~1,5 GB + Next-Build + git
CT_CORES="${CPU:-2}"             # vCPU – Next.js-Build + Laufzeit
CT_MEMORY="${RAM:-4096}"         # MB – Next.js-Webpack-Build braucht Luft
CT_SWAP="${SWAP:-2048}"          # MB Puffer für Build-Spitzen
CT_BRIDGE="${BRIDGE:-vmbr0}"
CT_IP="${STATIC_IP:-}"           # z. B. 192.168.1.50/24, leer = DHCP
CT_GATEWAY="${GATEWAY:-}"        # z. B. 192.168.1.1 (nur bei statischer IP)
CT_PASSWORD="${CT_PASSWORD:-}"   # leer = automatisch generieren
UNPRIV="${UNPRIV:-1}"            # 1 = unprivileged (empfohlen)
APP_PORT="${PORT:-3001}"         # Web-Port im Container (Upstream-Dev-Port)
PORT_SET=false
[[ -n "${PORT:-}" ]] && PORT_SET=true

# Aktionen
UPDATE=false
UNINSTALL=false
STATUS_CHECK=false
NON_INTERACTIVE=0
ASSUME_YES=false
ERROR_REPORTED=0
CURRENT_STAGE="Initialisierung"

# Laufzeit-Zustand
CT_IP_ADDR=""
TEMPLATE_VOLID=""
PCT_ARCH=""

# ── Farben & Logging ────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CY=$'\033[1;36m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CY=""; CL=""
fi
info()  { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
ok()    { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
warn()  { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*" >&2; }
err()   { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }
header(){ printf '\n%s━━━ %s ━━━%s\n' "$CY" "$*" "$CL"; }

# ── Fehlerkette ─────────────────────────────────────────────────────────────
on_error() {
  local exit_code=$1 line=$2 cmd=$3
  ERROR_REPORTED=1
  trap - ERR
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$exit_code"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CT_ID:-<noch nicht gesetzt>}"
    printf 'Installer : v%s\n' "$INSTALLER_VERSION"
    printf '================================================\n'
  } >&2

  if [[ -n "${CT_ID:-}" ]] && command -v pct >/dev/null 2>&1 \
     && pct status "$CT_ID" &>/dev/null; then
    {
      printf -- '---- systemctl status %s ----\n' "$SERVICE_NAME"
      pct exec "$CT_ID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>&1 | tail -n 30 || true
      printf -- '---- journalctl -u %s -n 60 ----\n' "$SERVICE_NAME"
      pct exec "$CT_ID" -- journalctl -u "$SERVICE_NAME" -n 60 --no-pager 2>&1 | tail -n 60 || true
    } >&2
    printf 'Container %s wurde NICHT gelöscht – Inspektion: pct enter %s\n' "$CT_ID" "$CT_ID" >&2
    printf 'Aufräumen: pct stop %s && pct destroy %s --purge\n' "$CT_ID" "$CT_ID" >&2
  fi
  printf 'Für den vollen Trace erneut mit --debug starten.\n' >&2
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

die() {
  local line="${BASH_LINENO[0]:-$LINENO}"
  if [[ "${ERROR_REPORTED:-0}" != "1" ]]; then
    on_error 1 "$line" "die: $*"
  fi
  exit 1
}

usage() {
  cat <<EOF
${APP_NAME}-Installer für Proxmox VE (Installer v${INSTALLER_VERSION})

  bash euconform.sh [Optionen]

Aktion (ohne Angabe = Installation):
  --update           Vorhandene Installation aktualisieren (Git-Ref + Build + Service)
  --uninstall        Container samt Installation löschen (pct destroy --purge)
  --status           Status der Installation anzeigen
  --debug            Bash-Trace (set -x) für vollständige Fehlersuche
  --non-interactive  Keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  --yes              Bestätigung bei --uninstall überspringen
  -h, --help         Diese Hilfe

Container:
  --id ID            Container-ID (Default: pvesh nextid / nächste freie)
  --storage NAME     Storage fürs rootfs (Default: automatisch, Thin-Pool bevorzugt)
  --rootfs GB        Disk-Größe in GB (Default: ${CT_ROOTFS})
  --cores N          vCPUs (Default: ${CT_CORES})
  --memory MB        RAM in MB (Default: ${CT_MEMORY})
  --swap MB          Swap in MB (Default: ${CT_SWAP})
  --bridge BR        Netzwerk-Bridge (Default: ${CT_BRIDGE})
  --ip CIDR          Statt DHCP, z. B. 192.168.1.50/24 (+ --gateway 192.168.1.1)
  --gateway GW       Gateway für statische IP
  --password PW      Root-Passwort des CTs (Default: automatisch generiert)
  --privileged       Privileged Container (nicht empfohlen)

EuConform:
  --port PORT        Web-Port im Container (Default: ${APP_PORT}, nur >= 1024)
  --version REF      Upstream-Git-Ref pinnen (Branch oder Tag, Default: ${REPO_BRANCH})

Umgebungsvariablen: CTID CPU RAM DISK SWAP UNPRIV BRIDGE STATIC_IP GATEWAY
                    STORAGE CT_PASSWORD PORT VERSION
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
need_val() {
  if (($2 < 2)); then
    err "Option $1 braucht einen Wert."
    usage >&2
    exit 1
  fi
}

parse_args() {
  # ECHTES bash -c-Muster: Option hinter dem schließenden Anführungszeichen
  # landet als $0 beim Script – wieder einsortieren.
  if [[ "${0:-}" == --* ]]; then
    set -- "$0" "$@"
  fi

  local -a norm=()
  local a
  for a in "$@"; do
    if [[ "$a" == --*=* ]]; then
      norm+=("${a%%=*}" "${a#*=}")
    else
      norm+=("$a")
    fi
  done
  set -- ${norm[@]+"${norm[@]}"}

  while (($#)); do
    case "$1" in
      --id|--ctid)       need_val "$1" "$#"; CT_ID="$2"; shift 2 ;;
      --storage)         need_val "$1" "$#"; CT_STORAGE="$2"; shift 2 ;;
      --rootfs)          need_val "$1" "$#"; CT_ROOTFS="$2"; shift 2 ;;
      --cores)           need_val "$1" "$#"; CT_CORES="$2"; shift 2 ;;
      --memory)          need_val "$1" "$#"; CT_MEMORY="$2"; shift 2 ;;
      --swap)            need_val "$1" "$#"; CT_SWAP="$2"; shift 2 ;;
      --bridge)          need_val "$1" "$#"; CT_BRIDGE="$2"; shift 2 ;;
      --ip)              need_val "$1" "$#"; CT_IP="$2"; shift 2 ;;
      --gateway)         need_val "$1" "$#"; CT_GATEWAY="$2"; shift 2 ;;
      --password)        need_val "$1" "$#"; CT_PASSWORD="$2"; shift 2 ;;
      --port)            need_val "$1" "$#"; APP_PORT="$2"; PORT_SET=true; shift 2 ;;
      --version)         need_val "$1" "$#"; REPO_REF="$2"; REF_SET=true; shift 2 ;;
      --privileged)      UNPRIV=0; shift ;;
      --unprivileged)    UNPRIV=1; shift ;;
      --update)          UPDATE=true; shift ;;
      --uninstall)       UNINSTALL=true; shift ;;
      --status)          STATUS_CHECK=true; shift ;;
      --yes|-y)          ASSUME_YES=true; shift ;;
      --non-interactive) NON_INTERACTIVE=1; shift ;;
      --debug|-x)        set -x; shift ;;
      -h|--help)         usage; exit 0 ;;
      -*)                err "Unbekannte Option: $1"; usage >&2; exit 1 ;;
      *)                 err "Unerwartetes Argument: $1"; usage >&2; exit 1 ;;
    esac
  done

  local actions=0
  [[ "$UPDATE" == true ]] && actions=$((actions + 1))
  [[ "$UNINSTALL" == true ]] && actions=$((actions + 1))
  [[ "$STATUS_CHECK" == true ]] && actions=$((actions + 1))
  if ((actions > 1)); then
    die "Bitte nur eine Aktion angeben (--update, --uninstall ODER --status)."
  fi
}

# ── Root & Validierung ──────────────────────────────────────────────────────
require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
  command -v pct >/dev/null 2>&1 || die "pct nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
}

is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }

validate_int() { # <name> <value> <min> <max>
  local name=$1 value=$2 min=$3 max=$4
  is_uint "$value" || die "${name} muss numerisch sein (ist '${value}')."
  ((10#$value >= min && 10#$value <= max)) \
    || die "${name} muss zwischen ${min} und ${max} liegen (ist '${value}')."
}

validate_ipv4() {
  local ip=$1 o
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do
    ((10#$o <= 255)) || return 1
  done
  return 0
}

validate_cidr() {
  local cidr=$1
  [[ "$cidr" == */* ]] || return 1
  local ip=${cidr%/*} prefix=${cidr#*/}
  validate_ipv4 "$ip" || return 1
  [[ "$prefix" =~ ^[0-9]{1,2}$ ]] || return 1
  ((10#$prefix <= 32)) || return 1
  return 0
}

validate_flags() {
  [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] \
    || die "Hostname '${CT_HOSTNAME}' ungültig (nur Kleinbuchstaben, Ziffern, Bindestriche)."
  validate_int "--cores" "$CT_CORES" 1 64
  validate_int "--memory" "$CT_MEMORY" 256 65536
  validate_int "--swap" "$CT_SWAP" 0 65536
  validate_int "--rootfs" "$CT_ROOTFS" 1 1024
  validate_int "--port" "$APP_PORT" 1024 65535
  [[ "$UNPRIV" == "1" || "$UNPRIV" == "0" ]] || die "UNPRIV muss 0 oder 1 sein (ist '${UNPRIV}')."
  [[ "$REPO_REF" =~ ^[A-Za-z0-9._/@+-]+$ ]] \
    || die "--version '${REPO_REF}': erlaubt sind Buchstaben, Ziffern und . _ / @ + -"
  if [[ -n "$CT_IP" ]]; then
    validate_cidr "$CT_IP" || die "--ip '${CT_IP}' ist kein gültiges IPv4-CIDR (z. B. 192.168.1.50/24)."
  fi
  if [[ -n "$CT_GATEWAY" ]]; then
    validate_ipv4 "$CT_GATEWAY" || die "--gateway '${CT_GATEWAY}' ist keine gültige IPv4-Adresse."
  fi
  if [[ -n "$CT_ID" ]]; then
    validate_ctid_format "$CT_ID"
  fi
}

validate_ctid_format() {
  local id=$1
  [[ "$id" =~ ^[0-9]+$ ]] || die "Container-ID muss numerisch sein (ist '${id}')."
  ((10#$id >= 100 && 10#$id <= 999999999)) \
    || die "Container-ID muss zwischen 100 und 999999999 liegen (ist '${id}')."
}

ct_occupied() {
  local id=$1
  pct status "$id" &>/dev/null || qm status "$id" &>/dev/null
}

# ── Interaktion ─────────────────────────────────────────────────────────────
ask() { # <prompt> <default> <zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if [[ -n "$default" ]]; then
    read -r -p "${prompt} [${default}]: " answer || true
  else
    read -r -p "${prompt}: " answer || true
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}

ask_yes_no() { # <prompt> <default: y|n>
  local prompt=$1 default=${2:-n} answer=""
  read -r -p "${prompt} [j/N]: " answer || true
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}

# ── Proxmox-Hilfsfunktionen ─────────────────────────────────────────────────
next_free_id() {
  local id="" used
  if command -v pvesh >/dev/null 2>&1; then
    id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null \
      | tr -d '"[:space:]' || true)
  fi
  if ! [[ "$id" =~ ^[0-9]+$ ]]; then
    used=$({ pct list 2>/dev/null; qm list 2>/dev/null; } | awk 'NR>1 {print $1}' || true)
    id=100
    while grep -qx "$id" <<< "$used"; do
      id=$((id + 1))
    done
  fi
  while ct_occupied "$id"; do
    id=$((id + 1))
  done
  printf '%s\n' "$id"
}

ct_hostname_of() {
  pct config "$1" 2>/dev/null | awk -F': ' '$1 == "hostname" {print $2; exit}' || true
}

find_ct_by_hostname() {
  local id
  for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}' || true); do
    if [[ "$(ct_hostname_of "$id")" == "$CT_HOSTNAME" ]]; then
      printf '%s\n' "$id"
      return 0
    fi
  done
  return 1
}

get_ct_ip() {
  pct exec "$1" -- ip -4 -o addr show dev eth0 2>/dev/null \
    | awk '{print $4}' | cut -d/ -f1 | head -n1 || true
}

host_arch() {
  case "$(uname -m)" in
    x86_64|amd64)   echo amd64 ;;
    aarch64|arm64)  echo arm64 ;;
    *)              echo amd64 ;;
  esac
}

select_storage() {
  CURRENT_STAGE="Storage-Auswahl"
  if [[ -n "$CT_STORAGE" ]]; then
    pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1}' \
      | grep -qx "$CT_STORAGE" || die "Storage '${CT_STORAGE}' existiert nicht oder unterstützt kein rootdir."
    return 0
  fi

  local -a thin=() other=()
  local name type
  while read -r name type; do
    [[ -n "$name" ]] || continue
    case "$type" in
      lvmthin|zfspool|btrfs) thin+=("$name") ;;
      dir|lvm)               other+=("$name") ;;
    esac
  done < <(pvesm status --content rootdir 2>/dev/null | awk 'NR>1 {print $1, $2}')

  if ((${#thin[@]})); then
    CT_STORAGE="${thin[0]}"
    info "Storage automatisch gewählt: ${CT_STORAGE} (Thin-Pool)"
  elif ((${#other[@]})); then
    CT_STORAGE="${other[0]}"
    warn "Kein Thin-Pool verfügbar – nutze '${CT_STORAGE}'. Prüfe den freien Platz!"
  else
    die "Kein Storage mit rootdir-Unterstützung gefunden."
  fi
}

select_template() {
  CURRENT_STAGE="Template"
  info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null

  PCT_ARCH=$(host_arch)
  local tpl="" ver
  for ver in 13 12; do
    tpl=$(pveam available --section system 2>/dev/null | awk '{print $2}' \
      | grep -E "^debian-${ver}-standard_[^[:space:]]+_${PCT_ARCH}\\.tar\\.[a-z0-9]+$" \
      | sort -V | tail -n1 || true)
    if [[ -n "$tpl" ]]; then break; fi
  done
  [[ -n "$tpl" ]] || die "Kein debian-13/12-standard-Template für Architektur ${PCT_ARCH} gefunden (pveam available leer?)."

  if ! pveam list local 2>/dev/null | awk '{print $1}' | grep -qF "$tpl"; then
    info "Lade Template ${tpl} nach local"
    pveam download local "$tpl" >/dev/null 2>&1 || true
  fi

  TEMPLATE_VOLID=$(pveam list local 2>/dev/null | awk '{print $1}' \
    | grep -F "$tpl" | head -n1 || true)
  [[ -n "$TEMPLATE_VOLID" ]] || die "Template ${tpl} wurde nicht in 'local' gefunden."
  ok "Template: ${TEMPLATE_VOLID}"
}

create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${CT_BRIDGE}"
  if [[ -n "$CT_IP" ]]; then
    net+=",ip=${CT_IP}"
    [[ -n "$CT_GATEWAY" ]] && net+=",gw=${CT_GATEWAY}"
  else
    net+=",ip=dhcp"
  fi

  local -a args=(
    "$CT_ID" "$TEMPLATE_VOLID"
    --hostname "$CT_HOSTNAME"
    --cores "$CT_CORES"
    --memory "$CT_MEMORY"
    --swap "$CT_SWAP"
    --rootfs "${CT_STORAGE}:${CT_ROOTFS}"
    --net0 "$net"
    --unprivileged "$UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 1
    --description "${APP_NAME} – ${REPO_URL}"
  )
  [[ -n "$CT_PASSWORD" ]] && args+=(--password "$CT_PASSWORD")

  info "Erstelle Container ${CT_ID}: ${CT_CORES} vCPU, ${CT_MEMORY} MB RAM, ${CT_ROOTFS} GB Disk, ${CT_STORAGE}"
  pct create "${args[@]}"
  ok "Container ${CT_ID} erstellt und gestartet"
}

wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for ((i = 1; i <= 60; i++)); do
    if pct status "$CT_ID" 2>/dev/null | grep -q running; then break; fi
    sleep 1
  done
  pct status "$CT_ID" 2>/dev/null | grep -q running || die "Container ${CT_ID} läuft nach 60 s nicht."

  for ((i = 1; i <= 90; i++)); do
    CT_IP_ADDR=$(get_ct_ip "$CT_ID")
    if [[ -n "$CT_IP_ADDR" ]]; then break; fi
    sleep 1
  done
  [[ -n "$CT_IP_ADDR" ]] || {
    pct exec "$CT_ID" -- ip addr 2>/dev/null || true
    die "Container ${CT_ID} hat keine IPv4-Adresse erhalten."
  }
  ok "Container-IP: ${CT_IP_ADDR}"
}

# ── App-Installation ────────────────────────────────────────────────────────
install_app() {
  CURRENT_STAGE="App-Installation"

  info "Installiere Basis-Abhängigkeiten im Container"
  pct exec "$CT_ID" -- env DEBIAN_FRONTEND=noninteractive bash -c '
    set -Eeuo pipefail
    apt-get update -qq
    apt-get install -y -qq ca-certificates curl gnupg git
  '

  info "Installiere Node.js ${NODE_MAJOR}.x (NodeSource) und pnpm ${PNPM_VERSION}"
  pct exec "$CT_ID" -- bash -c "set -Eeuo pipefail; curl -fsSL https://deb.nodesource.com/setup_${NODE_MAJOR}.x | bash -"
  pct exec "$CT_ID" -- env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nodejs
  pct exec "$CT_ID" -- npm install --global --silent "pnpm@${PNPM_VERSION}"
  pct exec "$CT_ID" -- bash -c 'command -v node >/dev/null && command -v pnpm >/dev/null'

  info "Lege Dienstbenutzer ${APP_USER} an"
  pct exec "$CT_ID" -- bash -c "set -Eeuo pipefail; id -u '${APP_USER}' >/dev/null 2>&1 || useradd --system --create-home --home-dir '${APP_HOME}' --shell /usr/sbin/nologin '${APP_USER}'"

  info "Klonen von ${REPO_URL} (Ref: ${REPO_REF}) nach ${INSTALL_DIR}"
  pct exec "$CT_ID" -- bash -c "set -Eeuo pipefail; git clone --depth 1 --branch '${REPO_REF}' '${REPO_URL}' '${INSTALL_DIR}'; chown -R '${APP_USER}:${APP_USER}' '${INSTALL_DIR}'"

  info "Baue Web-App als ${APP_USER} (pnpm install + Next.js-Build, dauert 1–3 Minuten)"
  pct exec "$CT_ID" -- runuser -u "$APP_USER" -- env \
    HOME="$APP_HOME" NEXT_TELEMETRY_DISABLED=1 HUSKY=0 CI=1 \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    APP_DIR="$INSTALL_DIR" bash -c '
      set -Eeuo pipefail
      cd "$APP_DIR"
      pnpm install --frozen-lockfile
      pnpm --filter @euconform/web... build
    '

  pct exec "$CT_ID" -- test -f "${INSTALL_DIR}/${WEB_SUBDIR}/.next/BUILD_ID" \
    || die "Next.js-Build hat kein ${INSTALL_DIR}/${WEB_SUBDIR}/.next/BUILD_ID erzeugt."
  ok "Web-App gebaut"
}

write_conf_file() {
  pct exec "$CT_ID" -- mkdir -p "$CONF_DIR"
  cat <<CONF | pct exec "$CT_ID" -- tee "$CONF_FILE" >/dev/null
APP_PORT=${APP_PORT}
REPO_REF=${REPO_REF}
CONF
  pct exec "$CT_ID" -- chmod 644 "$CONF_FILE"
}

write_service_unit() {
  CURRENT_STAGE="systemd-Service"
  pct exec "$CT_ID" -- mkdir -p /etc/systemd/system
  cat <<UNIT | pct exec "$CT_ID" -- tee "/etc/systemd/system/${SERVICE_NAME}.service" >/dev/null
[Unit]
Description=${APP_NAME} – EU AI Act Compliance Toolkit
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${INSTALL_DIR}/${WEB_SUBDIR}
Environment=NODE_ENV=production
Environment=NEXT_TELEMETRY_DISABLED=1
Environment=PORT=${APP_PORT}
ExecStart=/usr/bin/node ${INSTALL_DIR}/${WEB_SUBDIR}/node_modules/next/dist/bin/next start -H 0.0.0.0 -p ${APP_PORT}
Restart=always
RestartSec=3
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
UNIT
  ok "systemd-Unit ${SERVICE_NAME}.service geschrieben"
}

setup_service() {
  write_conf_file
  write_service_unit
  pct exec "$CT_ID" -- systemctl daemon-reload
  pct exec "$CT_ID" -- systemctl enable "$SERVICE_NAME"
  pct exec "$CT_ID" -- systemctl restart "$SERVICE_NAME"
  ok "Service aktiviert und gestartet"
}

verify() {
  CURRENT_STAGE="Verifikation"
  local ok_flag=1 code=000 i
  local service_tries="${VERIFY_SERVICE_TRIES:-30}"
  local http_tries="${VERIFY_HTTP_TRIES:-60}"

  for ((i = 1; i <= service_tries; i++)); do
    if pct exec "$CT_ID" -- systemctl is-active --quiet "$SERVICE_NAME"; then break; fi
    sleep 1
  done
  if pct exec "$CT_ID" -- systemctl is-active --quiet "$SERVICE_NAME"; then
    ok "Service ${SERVICE_NAME} ist aktiv"
  else
    err "Service ${SERVICE_NAME} ist NICHT aktiv"
    ok_flag=0
  fi

  for ((i = 1; i <= http_tries; i++)); do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
      "http://${CT_IP_ADDR}:${APP_PORT}${HEALTH_PATH}" 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then break; fi
    sleep 1
  done
  if [[ "$code" == "200" ]]; then
    ok "Web-UI antwortet unter http://${CT_IP_ADDR}:${APP_PORT}${HEALTH_PATH} (HTTP 200)"
  else
    err "Web-UI antwortet nicht auf Port ${APP_PORT} (HTTP ${code:-000})"
    ok_flag=0
  fi

  if ((!ok_flag)); then
    die "Verifikation fehlgeschlagen – Service oder HTTP-Check nicht grün."
  fi
}

installed_rev() {
  pct exec "$CT_ID" -- runuser -u "$APP_USER" -- git -C "$INSTALL_DIR" rev-parse --short HEAD 2>/dev/null | head -n1 || true
}

get_conf_value() { # <key>
  local key=$1
  pct exec "$CT_ID" -- cat "$CONF_FILE" 2>/dev/null \
    | sed -n "s/^${key}=//p" | head -n1 || true
}

summary() {
  local mode=${1:-install}
  local rev
  rev=$(installed_rev)
  [[ -n "$rev" ]] || rev="unbekannt"
  printf '\n'
  if [[ "$mode" == "update" ]]; then
    ok "${APP_NAME} wurde erfolgreich aktualisiert."
  else
    ok "${APP_NAME} wurde erfolgreich installiert."
  fi
  printf '  URL       : %shttp://%s:%s/%s\n' "$GN" "$CT_IP_ADDR" "$APP_PORT" "$CL"
  printf '  CTID      : %s (Hostname: %s)\n' "$CT_ID" "$CT_HOSTNAME"
  printf '  Ressourcen: %s vCPU, %s MB RAM, %s GB Disk (%s)\n' "$CT_CORES" "$CT_MEMORY" "$CT_ROOTFS" "$CT_STORAGE"
  printf '  Version   : %s (Git-Ref: %s)\n' "$rev" "$REPO_REF"
  if [[ -n "$CT_PASSWORD" ]]; then
    printf '  Root-PW   : %s (einmalig angezeigt – danach ändern)\n' "$CT_PASSWORD"
  fi
  printf '  Login     : keiner – die Web-App läuft rein clientseitig im Browser\n'
  printf '  Update    : %s --update --id %s\n' "$ONE_LINER" "$CT_ID"
  printf '  Status    : %s --status --id %s\n' "$ONE_LINER" "$CT_ID"
  printf '  Entfernen : %s --uninstall --id %s --yes\n' "$ONE_LINER" "$CT_ID"
  printf '  Konsole   : pct enter %s\n' "$CT_ID"
  printf '  Hinweis   : technische Orientierung, keine Rechtsberatung (EU AI Act).\n'
}

# ── Update ──────────────────────────────────────────────────────────────────
update_script() {
  CURRENT_STAGE="Update"
  pct status "$CT_ID" &>/dev/null || die "Container ${CT_ID} existiert nicht."
  if ! pct status "$CT_ID" 2>/dev/null | grep -q running; then
    info "Starte Container ${CT_ID}"
    pct start "$CT_ID"
  fi
  wait_for_container

  local saved_port saved_ref
  saved_port=$(get_conf_value APP_PORT)
  saved_ref=$(get_conf_value REPO_REF)
  [[ -n "$saved_port" ]] || saved_port="$APP_PORT"
  [[ -n "$saved_ref" ]] || saved_ref="$REPO_REF"
  if [[ "$PORT_SET" != true ]]; then
    APP_PORT="$saved_port"
  fi
  if [[ "$REF_SET" != true ]]; then
    REPO_REF="$saved_ref"
  fi
  validate_int "--port" "$APP_PORT" 1024 65535
  [[ "$REPO_REF" =~ ^[A-Za-z0-9._/@+-]+$ ]] \
    || die "--version '${REPO_REF}': erlaubt sind Buchstaben, Ziffern und . _ / @ + -"

  info "Aktualisiere ${APP_NAME} auf Ref '${REPO_REF}' (${REPO_URL})"
  pct exec "$CT_ID" -- runuser -u "$APP_USER" -- env \
    HOME="$APP_HOME" NEXT_TELEMETRY_DISABLED=1 HUSKY=0 CI=1 \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    APP_DIR="$INSTALL_DIR" TARGET_REF="$REPO_REF" bash -c '
      set -Eeuo pipefail
      cd "$APP_DIR"
      git fetch --depth 1 origin "$TARGET_REF"
      git checkout -f FETCH_HEAD
      pnpm install --frozen-lockfile
      pnpm --filter @euconform/web... build
    '
  pct exec "$CT_ID" -- test -f "${INSTALL_DIR}/${WEB_SUBDIR}/.next/BUILD_ID" \
    || die "Next.js-Build hat kein BUILD_ID erzeugt."

  write_conf_file
  write_service_unit
  pct exec "$CT_ID" -- systemctl daemon-reload
  pct exec "$CT_ID" -- systemctl enable "$SERVICE_NAME"
  pct exec "$CT_ID" -- systemctl restart "$SERVICE_NAME"

  verify
  summary update
}

# ── Status ──────────────────────────────────────────────────────────────────
status_script() {
  CURRENT_STAGE="Status"
  if [[ -z "$CT_ID" ]]; then
    CT_ID=$(find_ct_by_hostname || true)
  fi
  [[ -n "$CT_ID" ]] || die "Keine ${APP_NAME}-Installation gefunden (Hostname '${CT_HOSTNAME}')."
  pct status "$CT_ID" &>/dev/null || die "Container ${CT_ID} existiert nicht."

  local st host port ref svc="unbekannt" rev="unbekannt" code="---"
  st=$(pct status "$CT_ID" 2>/dev/null | awk '{print $2}')
  host=$(ct_hostname_of "$CT_ID")
  port="$APP_PORT"
  ref="unbekannt"
  if [[ "$st" == "running" ]]; then
    CT_IP_ADDR=$(get_ct_ip "$CT_ID")
    port=$(get_conf_value APP_PORT)
    ref=$(get_conf_value REPO_REF)
    [[ -n "$port" ]] || port="$APP_PORT"
    [[ -n "$ref" ]] || ref="unbekannt"
    if pct exec "$CT_ID" -- systemctl is-active --quiet "$SERVICE_NAME"; then
      svc="active"
    else
      svc="inactive"
    fi
    rev=$(installed_rev)
    [[ -n "$rev" ]] || rev="unbekannt"
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
      "http://${CT_IP_ADDR}:${port}${HEALTH_PATH}" 2>/dev/null || true)
    [[ -n "$code" ]] || code="000"
  fi

  header "${APP_NAME} – Status"
  printf '  Container : %s (%s)\n' "$CT_ID" "${host:-?}"
  printf '  Zustand   : %s\n' "$st"
  if [[ "$st" == "running" ]]; then
    printf '  URL       : http://%s:%s/\n' "$CT_IP_ADDR" "$port"
    printf '  Service   : %s\n' "$svc"
    printf '  HTTP /    : %s\n' "$code"
    printf '  Version   : %s (Git-Ref: %s)\n' "$rev" "$ref"
  fi
}

# ── Deinstallation ──────────────────────────────────────────────────────────
uninstall_script() {
  CURRENT_STAGE="Deinstallation"
  if [[ -z "$CT_ID" ]]; then
    CT_ID=$(find_ct_by_hostname || true)
  fi
  [[ -n "$CT_ID" ]] || die "Keine ${APP_NAME}-Installation gefunden (Hostname '${CT_HOSTNAME}')."
  pct status "$CT_ID" &>/dev/null || die "Container ${CT_ID} existiert nicht."
  local host
  host=$(ct_hostname_of "$CT_ID")
  [[ "$host" == "$CT_HOSTNAME" ]] \
    || die "Container ${CT_ID} ist nicht ${APP_NAME} (Hostname: ${host:-?})."

  if [[ "$ASSUME_YES" != true ]]; then
    if ((NON_INTERACTIVE)); then
      die "Zum Löschen --yes angeben (oder interaktiv bestätigen)."
    fi
    if ! ask_yes_no "Container ${CT_ID} (${host}) samt Installation löschen? Nicht umkehrbar!" n; then
      info "Abgebrochen."
      exit 0
    fi
  fi

  pct stop "$CT_ID" >/dev/null 2>&1 || true
  pct destroy "$CT_ID" --purge
  ok "Container ${CT_ID} gelöscht."
}

# ── Installation ────────────────────────────────────────────────────────────
interactive_install() {
  local input

  ask "Container-ID" "$CT_ID" input
  while true; do
    if ! [[ "$input" =~ ^[0-9]+$ ]] || ((10#$input < 100 || 10#$input > 999999999)); then
      warn "Container-ID muss numerisch und zwischen 100 und 999999999 liegen."
    elif ct_occupied "$input"; then
      warn "ID ${input} ist bereits belegt (CT oder VM)."
    else
      break
    fi
    ask "Container-ID" "$CT_ID" input
  done
  CT_ID="$input"

  while true; do
    ask "CPU-Kerne" "$CT_CORES" CT_CORES
    if is_uint "$CT_CORES" && ((10#$CT_CORES >= 1 && 10#$CT_CORES <= 64)); then break; fi
    warn "Bitte eine Zahl zwischen 1 und 64."
  done
  while true; do
    ask "RAM in MB" "$CT_MEMORY" CT_MEMORY
    if is_uint "$CT_MEMORY" && ((10#$CT_MEMORY >= 256 && 10#$CT_MEMORY <= 65536)); then break; fi
    warn "Bitte eine Zahl zwischen 256 und 65536."
  done
  while true; do
    ask "Disk in GB" "$CT_ROOTFS" CT_ROOTFS
    if is_uint "$CT_ROOTFS" && ((10#$CT_ROOTFS >= 1 && 10#$CT_ROOTFS <= 1024)); then break; fi
    warn "Bitte eine Zahl zwischen 1 und 1024."
  done

  if ask_yes_no "Unprivileged Container (empfohlen)?" y; then
    UNPRIV=1
  else
    UNPRIV=0
    warn "Privileged Container: mehr Rechte im Host-Kernel. Nur wenn die App es zwingend braucht."
  fi

  while true; do
    ask "Web-Port" "$APP_PORT" APP_PORT
    if is_uint "$APP_PORT" && ((10#$APP_PORT >= 1024 && 10#$APP_PORT <= 65535)); then break; fi
    warn "Port muss zwischen 1024 und 65535 liegen (Dienst läuft als Nicht-root)."
  done

  while true; do
    ask "Statische IP (CIDR, leer = DHCP)" "$CT_IP" CT_IP
    if [[ -z "$CT_IP" ]] || validate_cidr "$CT_IP"; then break; fi
    warn "Ungültiges IPv4-CIDR, z. B. 192.168.1.50/24."
  done
  if [[ -n "$CT_IP" ]]; then
    while true; do
      ask "Gateway" "$CT_GATEWAY" CT_GATEWAY
      if [[ -z "$CT_GATEWAY" ]] || validate_ipv4 "$CT_GATEWAY"; then break; fi
      warn "Ungültige IPv4-Adresse, z. B. 192.168.1.1."
    done
  fi

  ask "Root-Passwort für den Container (leer = generieren)" "$CT_PASSWORD" CT_PASSWORD
}

install_script() {
  validate_flags

  if [[ -n "$CT_ID" ]]; then
    if pct status "$CT_ID" &>/dev/null; then
      local existing_host
      existing_host=$(ct_hostname_of "$CT_ID")
      if [[ "$existing_host" != "$CT_HOSTNAME" ]]; then
        die "ID ${CT_ID} ist bereits belegt (Hostname: ${existing_host:-?})."
      fi
      if ((NON_INTERACTIVE)); then
        die "Container ${CT_ID} existiert bereits – Update mit --update --id ${CT_ID}."
      fi
      if ask_yes_no "Container ${CT_ID} existiert bereits. Update von ${APP_NAME} durchführen?" y; then
        UPDATE=true
        return 0
      fi
      info "Kein Update gewünscht – beende."
      exit 0
    elif qm status "$CT_ID" &>/dev/null; then
      die "ID ${CT_ID} ist bereits belegt (VM)."
    fi
  else
    local existing
    existing=$(find_ct_by_hostname || true)
    if [[ -n "$existing" ]]; then
      CT_ID="$existing"
      if ((NON_INTERACTIVE)); then
        die "Installation existiert bereits in CT ${CT_ID} – Update mit --update --id ${CT_ID}."
      fi
      if ask_yes_no "Container ${CT_ID} existiert bereits. Update von ${APP_NAME} durchführen?" y; then
        UPDATE=true
        return 0
      fi
      info "Kein Update gewünscht – beende."
      exit 0
    fi
    CT_ID=$(next_free_id)
  fi

  if ((!NON_INTERACTIVE)); then
    interactive_install
  fi

  validate_flags
  if [[ -z "$CT_PASSWORD" ]]; then
    CT_PASSWORD=$(openssl rand -base64 12 | tr -d '\n' 2>/dev/null || true)
    [[ -n "$CT_PASSWORD" ]] || CT_PASSWORD="euconform-$(date +%s)"
  fi

  select_storage
  select_template
  if ct_occupied "$CT_ID"; then
    die "ID ${CT_ID} ist inzwischen belegt (CT oder VM)."
  fi
  create_container
  wait_for_container
  install_app
  setup_service
  verify
  summary install
}

main() {
  parse_args "$@"
  require_root

  if [[ "$STATUS_CHECK" == true ]]; then
    status_script
    exit 0
  fi
  if [[ "$UNINSTALL" == true ]]; then
    uninstall_script
    exit 0
  fi
  if [[ "$UPDATE" == true ]]; then
    if [[ -z "$CT_ID" ]]; then
      CT_ID=$(find_ct_by_hostname || true)
      [[ -n "$CT_ID" ]] || die "Keine ${APP_NAME}-Installation gefunden – bitte --id angeben."
    fi
    update_script
    exit 0
  fi

  install_script
  if [[ "$UPDATE" == true ]]; then
    update_script
  fi
}

main "$@"
