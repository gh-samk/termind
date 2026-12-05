#!/usr/bin/env bash
# termind-cloud – viele termind-Instanzen auf einem Server betreiben.
#
# Jede Instanz läuft in einem eigenen Container mit eigener Datenbank.
# Ein gemeinsamer Caddy holt automatisch HTTPS-Zertifikate für alle Domains.
#
#   termind-cloud init <acme-email>          Grundgerüst und Caddy starten
#   termind-cloud create <name> <domain>     neue Instanz anlegen
#   termind-cloud list                       alle Instanzen mit Version, Kunde, Tarif und Status
#   termind-cloud render <name>|--all        nach einer Änderung an instance.env neu erzeugen und starten
#   termind-cloud adopt <name>|--all         Instanz ohne instance.env übernehmen (einmalig beim Umstieg)
#   termind-cloud update <name>|--all        Backup, neu erzeugen, Image ziehen und neu starten
#   termind-cloud backup <name>|--all        Backup nach $BASE/backups/<name>/
#   termind-cloud restore <name> </pfad>     Backup zurückspielen (.tar.gz, .db.gz oder .db, vollständiger Pfad)
#   termind-cloud logs <name>                Logs ansehen
#   termind-cloud delete <name>              Instanz stoppen und Daten archivieren
#
# Umgebungsvariablen:
#   TERMIND_BASE    Ablage (Standard /srv/termind)
#   TERMIND_REPO    Image ohne Tag (Standard ghcr.io/gh-samk/termind)
#   TERMIND_TAG     Version für neue Instanzen (Standard 1.0); danach gilt IMAGE_TAG in instance.env
#   TERMIND_MEMORY  Speicherlimit pro Instanz (Standard 256m)
#   RCLONE_REMOTE   optional, z. B. "hetzner:termind-backups" – Backups werden dorthin kopiert
#   BACKUP_KEEP     wie viele lokale Backups je Instanz bleiben (Standard 14, bei Instanzen mit Manifest HOST_BACKUP_KEEP)
#   TERMIND_TIMEOUT Zeitlimit in Sekunden für Kopieren und Sichern (Standard 300, nur wo timeout vorhanden ist)
#
# Pro Instanz gibt es $BASE/instances/<name>/instance.env (Format siehe docs/INSTANZ-MANIFEST.md).
# compose.yml und die Caddy-Datei werden daraus erzeugt und nicht von Hand geändert.

set -euo pipefail

BASE="${TERMIND_BASE:-/srv/termind}"
REPO="${TERMIND_REPO:-ghcr.io/gh-samk/termind}"
TAG="${TERMIND_TAG:-1.0}"
MEMORY="${TERMIND_MEMORY:-256m}"
NETWORK="termind-net"
KEEP="${BACKUP_KEEP:-14}"
[[ "$KEEP" =~ ^[1-9][0-9]{0,5}$ ]] || { echo "Fehler: BACKUP_KEEP muss eine ganze Zahl ab 1 sein" >&2; exit 1; }
TIMEOUT_SECS="${TERMIND_TIMEOUT:-300}"
[[ "$TIMEOUT_SECS" =~ ^[1-9][0-9]{0,5}$ ]] || { echo "Fehler: TERMIND_TIMEOUT muss eine ganze Zahl ab 1 sein" >&2; exit 1; }
# Zeitlimit für Befehle, die an Dateien des Containers hängen können (FIFO, riesige Dateien); ohne timeout (macOS) ungebremst
tmo() { if command -v timeout >/dev/null 2>&1; then timeout "$TIMEOUT_SECS" "$@"; else "$@"; fi; }
# Nur GNU mv kennt -T (nie in ein Ordnerziel verschieben)
MV_T=0; if mv --version 2>/dev/null | grep -q GNU; then MV_T=1; fi

die() { echo "Fehler: $*" >&2; exit 1; }
info() { echo "→ $*"; }

need() { command -v "$1" >/dev/null 2>&1 || die "$1 wird benötigt"; }
need docker
docker compose version >/dev/null 2>&1 || die "docker compose (v2) wird benötigt"

valid_name() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9-]{1,30}$ ]] || die "Name nur aus a-z, 0-9 und Bindestrich (2–31 Zeichen)"
  case "$1" in caddy | net | backups | archive | instances) die "Der Name $1 ist reserviert" ;; esac
}
valid_domain() { [[ "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$ ]] || die "Ungültige Domain: $1"; }
inst_dir() { echo "$BASE/instances/$1"; }
exists() { [[ -f "$(inst_dir "$1")/compose.yml" ]]; }
names() { [[ -d "$BASE/instances" ]] && find "$BASE/instances" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | sort || true; }

caddy_reload() {
  docker exec termind-caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1
}

cmd_init() {
  local email="${1:-}"
  [[ "$email" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "Aufruf: init <acme-email>"
  mkdir -p "$BASE"/{instances,backups,caddy/sites,archive}
  chmod 700 "$BASE"/instances "$BASE"/backups "$BASE"/archive
  docker network inspect "$NETWORK" >/dev/null 2>&1 || docker network create "$NETWORK" >/dev/null
  cat >"$BASE/caddy/Caddyfile" <<EOF
{
	email $email
}

import /etc/caddy/sites/*.caddy
EOF
  cat >"$BASE/caddy/compose.yml" <<EOF
services:
  caddy:
    image: caddy:2-alpine
    container_name: termind-caddy
    restart: unless-stopped
    ports: ["80:80", "443:443", "443:443/udp"]
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./sites:/etc/caddy/sites:ro
      - caddy-data:/data
      - caddy-config:/config
    networks: [$NETWORK]
networks:
  $NETWORK:
    external: true
volumes:
  caddy-data:
  caddy-config:
EOF
  # leere Site-Datei, damit der Import nicht fehlschlägt
  [[ -n "$(ls -A "$BASE/caddy/sites")" ]] || echo "# Instanzen werden hier eingetragen" >"$BASE/caddy/sites/_leer.caddy"
  (cd "$BASE/caddy" && docker compose up -d)
  info "Fertig. Jetzt mit 'create <name> <domain>' Instanzen anlegen."
}

# --- Manifest (instance.env) -------------------------------------------------

M_KEYS="MANIFEST_VERSION NAME DOMAIN IMAGE_TAG MEMORY CPUS CUSTOMER CONTACT PLAN CREATED HOST_BACKUP_KEEP ALLOW_PRIVATE_HOSTS CALENDAR_SYNC_MINUTES BACKUP_HOURS"

merr() { echo "Fehler: ${MF:-}: $*" >&2; return 1; }

# Prüft M_<KEY> gegen eine Regex (leer nur, wenn die Regex es erlaubt)
chk() { local v="M_$1"; [[ "${!v}" =~ $2 ]] || merr "$1 ungültig ($3)"; }

# Liest instance.env zeilenweise (kein source) in die Variablen M_<KEY> und prüft sie.
read_manifest() {
  local f line key val ln=0 bad="" seen="" k re_dq='^"(.*)"$' re_sq="^'(.*)'\$"
  f="$(inst_dir "$1")/instance.env"; MF="$f"
  [[ -f "$f" ]] || { echo "Fehler: $1 hat kein instance.env – zuerst 'adopt $1' ausführen" >&2; return 1; }
  for k in $M_KEYS; do printf -v "M_$k" '%s' ""; done
  M_MEMORY="$MEMORY"; M_CPUS="1.0"; M_HOST_BACKUP_KEEP="$KEEP"
  while IFS= read -r line || [[ -n "$line" ]]; do
    ln=$((ln + 1))
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    if [[ -z "$line" || "$line" == \#* ]]; then continue; fi
    if [[ "$line" != *=* ]]; then bad="${bad:-Zeile $ln: erwartet KEY=wert}"; continue; fi
    key="${line%%=*}"; val="${line#*=}"
    if [[ ! "$key" =~ ^[A-Z_]+$ ]]; then bad="${bad:-Zeile $ln: ungültiger Schlüssel „$key“}"; continue; fi
    case " $seen " in *" $key "*) bad="${bad:-Zeile $ln: doppelter Schlüssel $key}"; continue ;; esac
    seen="$seen $key"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ "$val" =~ $re_dq ]]; then val="${BASH_REMATCH[1]}"; elif [[ "$val" =~ $re_sq ]]; then val="${BASH_REMATCH[1]}"; fi
    case " $M_KEYS " in
      *" $key "*) printf -v "M_$key" '%s' "$val" ;;
      *) bad="${bad:-Zeile $ln: unbekannter Schlüssel $key}" ;;
    esac
  done <"$f"
  [[ "$M_MANIFEST_VERSION" == 1 ]] || merr "MANIFEST_VERSION=$M_MANIFEST_VERSION wird von diesem Skript nicht unterstützt (erwartet 1)" || return 1
  [[ -z "$bad" ]] || merr "$bad" || return 1
  (valid_name "$M_NAME") 2>/dev/null || merr "NAME ungültig oder reserviert: $M_NAME (a-z, 0-9, -, 2–31 Zeichen)" || return 1
  [[ "$M_NAME" == "$1" ]] || merr "NAME ($M_NAME) passt nicht zum Ordnernamen ($1)" || return 1
  (valid_domain "$M_DOMAIN") 2>/dev/null || merr "DOMAIN ungültig: $M_DOMAIN" || return 1
  chk IMAGE_TAG '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$' "z. B. 1.0" || return 1
  chk MEMORY '^[0-9]+[kmg]$' "z. B. 256m" || return 1
  chk CPUS '^[0-9]+(\.[0-9]+)?$' "z. B. 1.0" || return 1
  chk HOST_BACKUP_KEEP '^[1-9][0-9]{0,5}$' "ganze Zahl ab 1" || return 1
  chk ALLOW_PRIVATE_HOSTS '^(true|false)?$' "true oder false" || return 1
  chk CALENDAR_SYNC_MINUTES '^(0|[1-9][0-9]{0,5})?$' "ganze Zahl ab 0" || return 1
  chk BACKUP_HOURS '^(0|[1-9][0-9]{0,5})?$' "ganze Zahl ab 0" || return 1
  for k in CUSTOMER CONTACT PLAN CREATED; do chk "$k" '^[^[:cntrl:]]*$' "keine Steuerzeichen" || return 1; done
}

write_manifest() { # write_manifest <name> <domain> <tag> <memory> <cpus> <created> [zusatzzeilen]
  (umask 077; : >"$(inst_dir "$1")/instance.env") || return 1
  cat >"$(inst_dir "$1")/instance.env" <<EOF
# termind-Instanz. Nach Änderungen: termind-cloud render $1
# Keine Geheimnisse hier. Optional: ALLOW_PRIVATE_HOSTS=true, CALENDAR_SYNC_MINUTES=5, BACKUP_HOURS=24
MANIFEST_VERSION=1
NAME=$1
DOMAIN=$2
IMAGE_TAG=$3
MEMORY=$4
CPUS=$5
CUSTOMER=
CONTACT=
PLAN=
CREATED=$6
HOST_BACKUP_KEEP=$KEEP
EOF
  printf '%s' "${7:-}" >>"$(inst_dir "$1")/instance.env" && chmod 600 "$(inst_dir "$1")/instance.env"
}

# Ist die Domain schon als erstes Feld der ersten Zeile einer fremden Caddy-Datei eingetragen?
domain_taken() { # domain [eigene-instanz]
  local f
  for f in "$BASE"/caddy/sites/*.caddy; do
    [[ -e "$f" && "$f" != "$BASE/caddy/sites/${2:-}.caddy" ]] || continue
    awk -v d="$1" 'FNR == 1 && $1 == d { f = 1 } END { exit !f }' "$f" && return 0
  done
  return 1
}

# Erzeugt compose.yml und Caddy-Datei aus dem Manifest. Bei ungültigem Manifest wird nichts geschrieben.
render_one() {
  local n="$1" dir extra="" k v
  dir="$(inst_dir "$n")"
  read_manifest "$n" || return 1
  [[ "$REPO" =~ ^[A-Za-z0-9][A-Za-z0-9._:/-]*$ ]] || { echo "Fehler: TERMIND_REPO ungültig: $REPO" >&2; return 1; }
  [[ -d "$BASE/caddy/sites" ]] || { echo "Fehler: Bitte zuerst 'init' ausführen" >&2; return 1; }
  if domain_taken "$M_DOMAIN" "$n"; then echo "Fehler: Domain $M_DOMAIN ist schon vergeben" >&2; return 1; fi
  chmod 700 "$BASE/instances" 2>/dev/null || true
  for k in ALLOW_PRIVATE_HOSTS CALENDAR_SYNC_MINUTES BACKUP_HOURS; do
    v="M_$k"; if [[ -n "${!v}" ]]; then extra+=$'\n'"      $k: \"${!v}\""; fi
  done
  (umask 077; : >"$dir/compose.yml") || return 1
  cat >"$dir/compose.yml" <<EOF
services:
  termind:
    image: $REPO:$M_IMAGE_TAG
    container_name: termind-$n
    restart: unless-stopped
    environment:
      PUBLIC_URL: https://$M_DOMAIN
      TRUST_PROXY: "true"$extra
    volumes:
      - ./data:/data
    networks: [$NETWORK]
    pids_limit: 200
    cpus: $M_CPUS
    mem_limit: $M_MEMORY
    read_only: true
    tmpfs: [/tmp]
    security_opt: ["no-new-privileges:true"]
    cap_drop: [ALL]
    logging:
      driver: json-file
      options: { max-size: "5m", max-file: "3" }
networks:
  $NETWORK:
    external: true
EOF
  chmod 600 "$dir/compose.yml" "$dir/instance.env" || return 1
  cat >"$BASE/caddy/sites/$n.caddy" <<EOF
$M_DOMAIN {
	encode zstd gzip
	reverse_proxy termind-$n:3000
}
EOF
  rm -f "$BASE/caddy/sites/_leer.caddy"
}

render_cmd_one() {
  render_one "$1" || return 1
  (cd "$(inst_dir "$1")" && docker compose up -d) || return 1
  caddy_reload || { echo "Fehler: Caddy konnte nicht neu geladen werden (Container läuft schon neu)" >&2; return 1; }
}
cmd_render() { each render_cmd_one "${1:-}"; }

# Einrichtungscode liegt in data/setup-token (die App liest ihn dort), nicht in der compose.yml.
# Grundsatz für data/ (gehört dem Container): Staging-Dateien liegen im root-eigenen Instanzordner,
# Rechte werden vorher dort gesetzt, hinein geht es nur per rename (ersetzt einen Symlink am Ziel, folgt ihm nicht).
install_data() { # install_data <staging-datei> <ziel in data/>
  if [[ "$MV_T" == 1 ]]; then mv -fT "$1" "$2"; return; fi
  # ohne GNU mv (macOS): Ziel darf kein Ordner sein
  [[ ! -d "$2" ]] && mv -f "$1" "$2"
}

put_token() { # put_token <name> <code>
  local d f tmp; d="$(inst_dir "$1")/data"; f="$d/setup-token"
  [[ -d "$d" && ! -L "$d" ]] || { echo "Fehler: $d ist kein Ordner oder ein Symlink" >&2; return 1; }
  [[ ! -L "$f" ]] || { echo "Fehler: $f ist ein Symlink, bitte prüfen" >&2; return 1; }
  [[ ! -e "$f" || -f "$f" ]] || { echo "Fehler: $f ist keine reguläre Datei, bitte prüfen" >&2; return 1; }
  tmp="$(mktemp "$(inst_dir "$1")/.setup-token.XXXXXX")" || return 1
  { printf '%s' "$2" >"$tmp" && chmod 600 "$tmp"; } || { rm -f "$tmp"; return 1; }
  chown -h 1000:1000 "$tmp" 2>/dev/null || true
  install_data "$tmp" "$f" || { rm -f "$tmp"; echo "Fehler: $f konnte nicht ersetzt werden" >&2; return 1; }
}

# Halbfertige Instanz entfernen und abbrechen
create_abort() { # create_abort <name> <meldung>
  local dir; dir="$(inst_dir "$1")"
  if [[ -f "$dir/compose.yml" ]]; then (cd "$dir" && docker compose down) >/dev/null 2>&1 || true; fi
  rm -rf "$dir" "$BASE/caddy/sites/$1.caddy"
  [[ -n "$(ls -A "$BASE/caddy/sites")" ]] || echo "# leer" >"$BASE/caddy/sites/_leer.caddy"
  die "$2"
}

cmd_create() {
  local name="${1:-}" domain="${2:-}"
  valid_name "$name"
  valid_domain "$domain"
  [[ -f "$BASE/caddy/Caddyfile" ]] || die "Bitte zuerst 'init' ausführen"
  exists "$name" && die "Instanz $name gibt es schon"
  domain_taken "$domain" && die "Domain $domain ist schon vergeben"
  local dir setup_token; dir="$(inst_dir "$name")"
  [[ ! -e "$dir" ]] || die "$dir existiert schon"
  setup_token="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
  mkdir -p "$dir/data" && chmod 700 "$dir/data" || create_abort "$name" "Ordner für $name konnte nicht angelegt werden"
  chown 1000:1000 "$dir/data" 2>/dev/null || true
  write_manifest "$name" "$domain" "$TAG" "$MEMORY" "1.0" "$(date -u +%F)" || create_abort "$name" "instance.env konnte nicht geschrieben werden"
  render_one "$name" || create_abort "$name" "Instanz $name nicht angelegt"
  put_token "$name" "$setup_token" || create_abort "$name" "Einrichtungscode konnte nicht gespeichert werden"
  (cd "$dir" && docker compose up -d) || create_abort "$name" "Container von $name konnte nicht gestartet werden"
  caddy_reload || echo "Warnung: Caddy konnte nicht neu geladen werden. Instanz $name läuft, HTTPS steht erst nach 'docker exec termind-caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile'" >&2
  info "Instanz $name läuft: https://$domain"
  info "Einrichtungslink (nur einmal gültig, an den Kunden geben): https://$domain/setup?token=$setup_token"
  info "Kunde, Kontakt und Tarif lassen sich in $dir/instance.env nachtragen, danach: termind-cloud render $name"
}

cmd_list() {
  printf "%-20s %-32s %-8s %-20s %-10s %s\n" NAME DOMAIN VERSION KUNDE TARIF STATUS
  for n in $(names); do
    local domain tag="?" cust="-" plan="-" status note=""
    domain="$(awk 'NR==1{print $1}' "$BASE/caddy/sites/$n.caddy" 2>/dev/null || echo "?")"
    if [[ ! -f "$(inst_dir "$n")/instance.env" ]]; then note="  (ohne Manifest – adopt ausführen)"
    elif read_manifest "$n" 2>/dev/null; then domain="$M_DOMAIN" tag="$M_IMAGE_TAG" cust="${M_CUSTOMER:--}" plan="${M_PLAN:--}"
    else note="  (instance.env ungültig – render zeigt den Fehler)"; fi
    status="$(docker inspect -f '{{.State.Status}}{{if .State.Health}} ({{.State.Health.Status}}){{end}}' "termind-$n" 2>/dev/null || echo "gestoppt")"
    printf "%-20s %-32s %-8s %-20s %-10s %s%s\n" "$n" "$domain" "$tag" "$cust" "$plan" "$status" "$note"
  done
}

# Wert hinter einem festen Zeilenanfang (erste Fundstelle) aus der alten compose.yml
tline() { awk -v p="$1" 'index($0, p) == 1 { print substr($0, length(p) + 1); exit }' "$2"; }

# Die alte compose.yml: der Heredoc aus dem früheren cmd_create, Zeichen für Zeichen
legacy_compose() { # legacy_compose <name> <image> <domain> <token> <mem>
  cat <<EOF
services:
  termind:
    image: $2
    container_name: termind-$1
    restart: unless-stopped
    environment:
      PUBLIC_URL: https://$3
      TRUST_PROXY: "true"
      SETUP_TOKEN: $4
    volumes:
      - ./data:/data
    networks: [$NETWORK]
    pids_limit: 200
    cpus: 1.0
    mem_limit: $5
    read_only: true
    tmpfs: [/tmp]
    security_opt: ["no-new-privileges:true"]
    cap_drop: [ALL]
    logging:
      driver: json-file
      options: { max-size: "5m", max-file: "3" }
networks:
  $NETWORK:
    external: true
EOF
}

legacy_caddy() { # legacy_caddy <name> <domain>
  printf '%s {\n\tencode zstd gzip\n\treverse_proxy termind-%s:3000\n}\n' "$2" "$1"
}

# Fehlt data/setup-token, ist es leer oder keine brauchbare Datei? Gelesen wird nur eine begrenzte Kopie.
need_token() { # need_token <instanzordner>
  local t r=0
  [[ -e "$1/data/setup-token" || -L "$1/data/setup-token" ]] || return 0
  t="$(mktemp)" || return 0
  if grab "$1/data/setup-token" "$t" 4096 && [[ -n "$(tr -d '[:space:]' <"$t")" ]]; then r=1; fi
  rm -f "$t"; return $r
}

# Übernimmt nur unveränderte, vom früheren Skript erzeugte Instanzen: die compose.yml wird aus wenigen
# Werten nachgebaut und muss Byte für Byte übereinstimmen.
adopt_one() {
  local n="$1" dir cf site domain img last repo tag mem tok created exp
  dir="$(inst_dir "$n")"; cf="$dir/compose.yml"; site="$BASE/caddy/sites/$n.caddy"
  if [[ -f "$dir/instance.env" ]]; then info "$n hat schon ein Manifest, übersprungen"; return 0; fi
  [[ -f "$site" ]] || { echo "Fehler: $n: Caddy-Datei $site fehlt" >&2; return 1; }
  domain="$(awk 'NR==1{print $1}' "$site")"
  img="$(tline "    image: " "$cf")"
  [[ -n "$img" ]] || { echo "Fehler: $n: keine image-Zeile in der compose.yml" >&2; return 1; }
  [[ "$img" != *@* ]] || { echo "Fehler: $n: Image $img ist an einen Digest gebunden. Bitte IMAGE_TAG von Hand setzen und instance.env selbst anlegen" >&2; return 1; }
  last="${img##*/}"
  if [[ "$last" == *:* ]]; then tag="${last##*:}"; repo="${img%:*}"; else tag=latest; repo="$img"; fi
  [[ "$repo" == "$REPO" ]] || { echo "Fehler: $n: Image $repo weicht von TERMIND_REPO ($REPO) ab. TERMIND_REPO=$repo setzen und erneut ausführen" >&2; return 1; }
  [[ "$(tline "      PUBLIC_URL: https://" "$cf")" == "$domain" ]] || { echo "Fehler: $n: PUBLIC_URL passt nicht zur Domain $domain der Caddy-Datei" >&2; return 1; }
  tok="$(tline "      SETUP_TOKEN: " "$cf")"; mem="$(tline "    mem_limit: " "$cf")"
  # Das frühere create erzeugte nur 48 Hex-Zeichen; alles andere würde den Einrichtungslink stillschweigend entwerten
  [[ "$tok" =~ ^[0-9a-f]{48}$ ]] || { echo "Fehler: $n: SETUP_TOKEN in der compose.yml hat nicht das erwartete Format (48 Hex-Zeichen). Bitte instance.env von Hand anlegen und 'render $n' ausführen. Nichts angelegt." >&2; return 1; }
  exp="$(mktemp)" || return 1
  legacy_compose "$n" "$img" "$domain" "$tok" "$mem" >"$exp"
  if ! cmp -s "$cf" "$exp" || ! legacy_caddy "$n" "$domain" | cmp -s "$site" -; then
    echo "Fehler: compose.yml oder Caddy-Datei von $n weicht von der Vorlage ab (von Hand geändert?). Bitte instance.env von Hand anlegen und 'render $n' ausführen. Nichts angelegt." >&2
    { diff "$cf" "$exp"; legacy_caddy "$n" "$domain" | diff "$site" -; } 2>/dev/null | sed -E -e 's/^([<>] [^:=]*[:=]).*/\1 ***/' -e 's/^([<>]) [^:=]*$/\1 ***/' | head -n 10 >&2 || true
    rm -f "$exp"; return 1
  fi
  rm -f "$exp"
  created="$(date -u -r "$cf" +%F 2>/dev/null || date -u +%F)"
  write_manifest "$n" "$domain" "$tag" "$mem" "1.0" "$created" || { rm -f "$dir/instance.env"; echo "Fehler: $n: instance.env konnte nicht geschrieben werden" >&2; return 1; }
  read_manifest "$n" || { rm -f "$dir/instance.env"; echo "Fehler: $n: übernommene Werte ungültig, instance.env nicht angelegt" >&2; return 1; }
  # Schon verschickter Einrichtungslink soll gültig bleiben
  if [[ "$tok" =~ ^[A-Za-z0-9_-]+$ ]] && need_token "$dir"; then
    put_token "$n" "$tok" || { rm -f "$dir/instance.env"; echo "Fehler: $n: Einrichtungscode nicht übernommen, instance.env entfernt" >&2; return 1; }
  fi
  info "Manifest für $n angelegt (Version $tag)"
  render_cmd_one "$n" || { echo "Hinweis: $n hat jetzt ein instance.env. Nach Behebung des Fehlers 'render $n' ausführen" >&2; return 1; }
}
cmd_adopt() { each adopt_one "${1:-}"; }

each() { # each <fn> <name>|--all
  local fn="$1" target="${2:-}"
  [[ -n "$target" ]] || die "Name oder --all angeben"
  if [[ "$target" == "--all" ]]; then
    local failed=0
    for n in $(names); do "$fn" "$n" || { echo "Fehler bei $n" >&2; failed=1; }; done
    return $failed
  else valid_name "$target"; exists "$target" || die "Unbekannte Instanz $target"; "$fn" "$target"; fi
}

update_one() {
  info "Aktualisiere $1 (vorher Backup)"
  backup_one "$1" || { echo "Fehler: Backup von $1 fehlgeschlagen, Update abgebrochen" >&2; return 1; }
  render_one "$1" || return 1
  (cd "$(inst_dir "$1")" && docker compose pull -q && docker compose up -d) || return 1
  caddy_reload || info "Hinweis: Caddy konnte nicht neu geladen werden"
}
cmd_update() { each update_one "${1:-}"; }

# Backup = Datenbank + Schlüssel (secret.key), sonst sind gespeicherte Passwörter nach einer Wiederherstellung unlesbar.
# data/ gehört dem Container: Symlinks werden nie gelesen, jeder Fehler bricht ab (Rückgabe 1).
# Aus data/ nur mit cp -P (folgt keinem Symlink) ins root-eigene work holen und dort prüfen
# Nur reguläre Dateien (FIFOs werden vor dem Öffnen abgelehnt), optional mit Größenlimit, mit Zeitlimit.
# Arbeitsordner (root, 700) auf der Platte unter backups/ statt in /tmp; ohne Rotation, die erfasst nur *.tar.gz
mkwork() { mkdir -p "$BASE/backups" 2>/dev/null; mktemp -d "$BASE/backups/.work.XXXXXX" 2>/dev/null || mktemp -d; }
grab() { # grab <src> <dst> [max-bytes]
  [[ -f "$1" && ! -L "$1" ]] || return 1
  # Größe ohne Öffnen prüfen (find folgt keinem Symlink, wc würde z. B. /dev/zero lesen)
  [[ -z "${3:-}" ]] || [[ -n "$(find "$1" -maxdepth 0 -type f -size -"$(($3 + 1))"c 2>/dev/null)" ]] || return 1
  tmo cp -P "$1" "$2" 2>/dev/null && [[ -f "$2" && ! -L "$2" ]] || return 1
  [[ -z "${3:-}" ]] || [[ "$(wc -c <"$2")" -le "$3" ]]
}
bfail() { rm -rf "$1"; echo "Fehler: Backup von $2 fehlgeschlagen: $3" >&2; return 1; }
backup_one() {
  local n="$1" ts dest work data keep arch f src list
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  # Aufbewahrung aus dem Manifest, sonst global
  keep="$(read_manifest "$n" 2>/dev/null && echo "$M_HOST_BACKUP_KEEP")" || {
    keep="$KEEP"
    if [[ -f "$(inst_dir "$n")/instance.env" ]]; then echo "Warnung: instance.env von $n ungültig, nutze BACKUP_KEEP=$KEEP" >&2; fi
  }
  dest="$BASE/backups/$n"; arch="$dest/$n-$ts.tar.gz"
  data="$(inst_dir "$n")/data"
  mkdir -p "$dest" && chmod 700 "$dest" || { echo "Fehler: Backup von $n: $dest nicht nutzbar" >&2; return 1; }
  work="$(mkwork)" || return 1
  [[ -d "$data" && ! -L "$data" ]] || bfail "$work" "$n" "$data ist kein Ordner oder ein Symlink" || return 1
  [[ -z "$(find "$data" "$data/backups" -maxdepth 1 -type l 2>/dev/null)" ]] || bfail "$work" "$n" "Symlink in $data oder $data/backups" || return 1
  if docker inspect -f '{{.State.Running}}' "termind-$n" 2>/dev/null | grep -q true; then
    src="/data/backups/manual-$ts.db"
    tmo docker exec "termind-$n" node server/index.js backup "$src" >/dev/null || bfail "$work" "$n" "Sicherung im Container" || return 1
    [[ ! -L "$data/backups" ]] || bfail "$work" "$n" "$data/backups ist ein Symlink" || return 1
    # Nicht über einen Host-Pfad (data/backups gehört dem Container), sondern im Container lesen und löschen; Limit 10 GiB
    tmo docker exec "termind-$n" cat "$src" 2>/dev/null | head -c 10737418241 >"$work/termind.db" || bfail "$work" "$n" "Datenbankkopie aus dem Container abgebrochen oder über 10 GiB" || return 1
    [[ -s "$work/termind.db" && "$(wc -c <"$work/termind.db")" -le 10737418240 ]] || bfail "$work" "$n" "Datenbankkopie aus dem Container leer, zu groß oder Zeitlimit" || return 1
    head -c 16 "$work/termind.db" | grep -q "SQLite format 3" || bfail "$work" "$n" "Datenbankkopie ist keine SQLite-Datenbank" || return 1
    tmo docker exec "termind-$n" rm -f "$src" >/dev/null 2>&1 || echo "Warnung: $src im Container von $n nicht gelöscht" >&2
    [[ -f "$work/termind.db" && ! -L "$work/termind.db" ]] || bfail "$work" "$n" "Datenbankkopie ist keine reguläre Datei" || return 1
  else
    # Container steht: Datenbank samt WAL-Datei kopieren (enthält ggf. noch nicht übernommene Änderungen)
    grab "$data/termind.db" "$work/termind.db" || bfail "$work" "$n" "termind.db nicht lesbar, Symlink oder Zeitlimit" || return 1
    if [[ -e "$data/termind.db-wal" || -L "$data/termind.db-wal" ]]; then grab "$data/termind.db-wal" "$work/termind.db-wal" || bfail "$work" "$n" "termind.db-wal nicht lesbar, Symlink oder Zeitlimit" || return 1; fi
  fi
  if [[ -e "$data/secret.key" || -L "$data/secret.key" ]]; then grab "$data/secret.key" "$work/secret.key" 65536 || bfail "$work" "$n" "secret.key nicht lesbar, Symlink, über 64 KiB oder Zeitlimit" || return 1; fi
  if [[ -f "$(inst_dir "$n")/instance.env" ]]; then cp "$(inst_dir "$n")/instance.env" "$work/instance.env" || bfail "$work" "$n" "instance.env nicht lesbar" || return 1; fi
  (cd "$work" && tmo tar -czf "$arch" *) || { rm -f "$arch"; bfail "$work" "$n" "Archiv nicht schreibbar"; return 1; }
  chmod 600 "$arch" || { rm -f "$arch"; bfail "$work" "$n" "chmod"; return 1; }
  list="$(tar -tzf "$arch")" && grep -qx termind.db <<<"$list" || { rm -f "$arch"; bfail "$work" "$n" "Archiv enthält keine termind.db"; return 1; }
  rm -rf "$work"
  # alte lokale Backups aufräumen, das frische bleibt immer
  ls -1t "$dest"/*.tar.gz 2>/dev/null | grep -vxF "$arch" | tail -n +"$keep" | xargs -r rm -f || true
  if [[ -n "${RCLONE_REMOTE:-}" ]]; then need rclone; rclone copy "$arch" "$RCLONE_REMOTE/$n/" --quiet || echo "Warnung: Backup von $n liegt lokal, Kopie nach $RCLONE_REMOTE fehlgeschlagen" >&2; fi
  info "Backup $n → $arch"
}
cmd_backup() { each backup_one "${1:-}"; }

# Schritt nach dem Stoppen gescheitert: Staging weg, Instanz mit altem Stand wieder starten
restore_undo() { # restore_undo <dir> <work> <datei>
  rm -rf "$2" "$1/.restore"
  if (cd "$1" && docker compose up -d) >/dev/null 2>&1; then
    die "Wiederherstellung fehlgeschlagen ($3), Instanz mit altem Stand neu gestartet"
  fi
  die "Wiederherstellung fehlgeschlagen ($3). Die Instanz ist gestoppt, bitte prüfen: docker compose -f $1/compose.yml up -d"
}
# Fehler in restore: ab dem Stopp muss die Instanz neu gestartet werden (nutzt dir, work, stopped von cmd_restore)
rfail() { if [[ "$stopped" == 1 ]]; then restore_undo "$dir" "$work" "$1"; fi; rm -rf "$work"; die "$1"; }
swap_fail() { # swap_fail <dir> <work>
  rm -rf "$2" "$1/.restore"
  die "Wiederherstellung unvollständig, Instanz bleibt gestoppt: bitte $1/data prüfen"
}

# Führt der Pfad physisch (Symlinks und .. aufgelöst) durch einen Ordner unter <instances>? Prüft alle Vorfahren-Ordner.
through_instance() { # through_instance <instances-physisch> <pfad>
  local p="$2" d r
  d="$(dirname "$p")"
  while :; do
    r="$(cd -P "$d" 2>/dev/null && pwd -P)" || r=""
    case "$r/" in "$1"/*) return 0 ;; esac
    [[ "$d" != "/" && "$d" != "." ]] || return 1
    d="$(dirname "$d")"
  done
}

cmd_restore() {
  local n="${1:-}" file="${2:-}"
  valid_name "$n"; exists "$n" || die "Unbekannte Instanz $n"
  [[ "$file" == /* ]] || die "Bitte den vollständigen Pfad angeben (beginnt mit /)"
  [[ -f "$file" ]] || die "Datei nicht gefunden: $file"
  local dir work list f st src fdir idir odir own=0 stopped=0; dir="$(inst_dir "$n")"
  [[ -d "$dir/data" && ! -L "$dir/data" ]] || die "$dir/data ist kein Ordner oder ein Symlink"
  # Quelle: kein Symlink. Führt der Pfad physisch durch einen Instanzordner (root-eigen, vom Container nicht änderbar),
  # gilt der Ablauf für das eigene data/: erst stoppen, dann auflösen, prüfen und kopieren.
  [[ ! -L "$file" ]] || die "Quelle ist ein Symlink: $file"
  idir="$(cd -P "$BASE/instances" && pwd -P)"; odir="$(cd -P "$dir/data" && pwd -P)"
  if through_instance "$idir" "$file"; then own=1; fi
  backup_one "$n" || echo "Hinweis: Sicherheitskopie vor dem Zurückspielen nicht möglich" >&2
  work="$(mkwork)" || die "Arbeitsordner nicht anlegbar"; src="$file"
  if [[ "$own" == 1 ]]; then
    # Quelle im eigenen data/: erst bei gestopptem Container auflösen, prüfen und kopieren (sonst tauscht der Container den Pfad)
    (cd "$dir" && docker compose stop) || { rm -rf "$work"; die "Instanz $n konnte nicht gestoppt werden, nichts zurückgespielt"; }
    stopped=1
    src="$work/quelle"
    fdir="$(cd -P "$(dirname "$file")" 2>/dev/null && pwd -P)" || restore_undo "$dir" "$work" "Quelle nicht auflösbar"
    case "$fdir/" in "$odir"/*) ;; *) restore_undo "$dir" "$work" "Quelle liegt nicht in $dir/data" ;; esac
    { [[ ! -L "$file" ]] && grab "$fdir/$(basename "$file")" "$src"; } || restore_undo "$dir" "$work" "Quelle nicht lesbar, keine reguläre Datei oder Zeitlimit"
  fi
  case "$file" in
    *.tar.gz)
      # nur flache Archive: keine Unterordner, keine Pfade mit /
      list="$(tmo tar -tzf "$src")" || rfail "Archiv nicht lesbar"
      if grep -qvE '^(\./?|(\./)?[^/]+)$' <<<"$list"; then rfail "Archiv enthält Unterordner oder ungültige Pfade, nicht zurückgespielt"; fi
      tmo tar -C "$work" --no-same-owner --no-same-permissions -xzf "$src" || rfail "Archiv nicht lesbar"
      # Symlinks und andere Nicht-Dateien nie übernehmen
      if [[ -n "$(find "$work" -mindepth 1 ! -type f)" ]]; then rfail "Archiv enthält Symlinks oder Ordner, nicht zurückgespielt"; fi
      # Archiv einer anderen Instanz nie zurückspielen (NAME aus der mitgesicherten instance.env, nur gelesen)
      if [[ -f "$work/instance.env" ]]; then
        f="$(grep -m1 '^NAME=' "$work/instance.env" | cut -d= -f2- | tr -d "\"'")" || true
        [[ "$f" == "$n" ]] || rfail "Archiv gehört zu einer anderen Instanz (${f:-ohne NAME}), nicht zurückgespielt"
      fi
      # nur erwartete Dateien behalten (instance.env bewusst nicht: die Instanz behält ihr Manifest)
      find "$work" -mindepth 1 ! -name termind.db ! -name termind.db-wal ! -name secret.key -exec rm -rf {} + 2>/dev/null || true
      ;;
    *.gz) tmo gunzip -c "$src" >"$work/termind.db" || rfail "Datei nicht lesbar: $file" ;;
    *) tmo cp "$src" "$work/termind.db" || rfail "Datei nicht lesbar: $file" ;;
  esac
  [[ -s "$work/termind.db" ]] || rfail "Im Backup wurde keine Datenbank gefunden"
  head -c 16 "$work/termind.db" | grep -q "SQLite format 3" || rfail "Das ist keine SQLite-Datenbank"
  if [[ "$stopped" != 1 ]]; then
    (cd "$dir" && docker compose stop) || { rm -rf "$work"; die "Instanz $n konnte nicht gestoppt werden, nichts zurückgespielt"; }
    stopped=1
  fi
  # Staging im root-eigenen Instanzordner (nur Dateien aus diesem Lauf), Rechte vorher setzen
  st="$dir/.restore"; rm -rf "$st"; mkdir "$st" || restore_undo "$dir" "$work" "Staging"
  for f in termind.db termind.db-wal secret.key; do
    [[ -f "$work/$f" ]] || continue
    { cp "$work/$f" "$st/$f" && chmod 600 "$st/$f"; } || restore_undo "$dir" "$work" "$f"
    chown -h 1000:1000 "$st/$f" 2>/dev/null || true
  done
  # Ordner an Stellen, die später nur per rm/rename ersetzt würden, jetzt erkennen (Container steht, kein Race)
  for f in termind.db-shm termind.db-wal secret.key; do
    if [[ -d "$dir/data/$f" ]]; then restore_undo "$dir" "$work" "data/$f ist ein Ordner"; fi
  done
  # DB zuerst: rename ersetzt atomar, scheitert es, ist nichts verändert
  install_data "$st/termind.db" "$dir/data/termind.db" || restore_undo "$dir" "$work" "termind.db"
  rm -f "$dir/data/termind.db-shm" || swap_fail "$dir" "$work"
  if [[ -f "$st/termind.db-wal" ]]; then install_data "$st/termind.db-wal" "$dir/data/termind.db-wal" || swap_fail "$dir" "$work"; else rm -f "$dir/data/termind.db-wal" || swap_fail "$dir" "$work"; fi
  if [[ -f "$st/secret.key" ]]; then install_data "$st/secret.key" "$dir/data/secret.key" || swap_fail "$dir" "$work"; fi
  rm -rf "$st"
  rm -rf "$work"
  (cd "$dir" && docker compose up -d) || die "Wiederhergestellt, aber $n startet nicht"
  info "Wiederhergestellt: $n aus $file"
}

cmd_logs() { valid_name "${1:-}"; docker logs --tail 200 -f "termind-$1"; }

cmd_delete() {
  local n="${1:-}"
  valid_name "$n"; exists "$n" || die "Unbekannte Instanz $n"
  read -r -p "Instanz $n wirklich löschen? Daten werden archiviert. [ja/nein] " ok
  [[ "$ok" == "ja" ]] || die "Abgebrochen"
  backup_one "$n" || true
  (cd "$(inst_dir "$n")" && docker compose down)
  rm -f "$BASE/caddy/sites/$n.caddy"
  [[ -n "$(ls -A "$BASE/caddy/sites")" ]] || echo "# leer" >"$BASE/caddy/sites/_leer.caddy"
  caddy_reload || true
  mv "$(inst_dir "$n")" "$BASE/archive/$n-$(date -u +%Y%m%dT%H%M%SZ)"
  info "Instanz $n entfernt, Daten liegen unter $BASE/archive/"
}

# Schreibende Befehle nicht gleichzeitig laufen lassen (nur wenn flock vorhanden ist)
case "${1:-}" in
  create | render | adopt | update | backup | restore | delete)
    if command -v flock >/dev/null 2>&1 && [[ -d "$BASE" ]]; then
      { exec 9>"$BASE/.lock"; } 2>/dev/null || die "Sperrdatei $BASE/.lock nicht anlegbar"
      flock -n 9 || die "Eine andere termind-cloud-Aktion läuft gerade (Sperre $BASE/.lock)"
    fi ;;
esac

case "${1:-}" in
  init) shift; cmd_init "$@" ;;
  create) shift; cmd_create "$@" ;;
  list) cmd_list ;;
  render) shift; cmd_render "$@" ;;
  adopt) shift; cmd_adopt "$@" ;;
  update) shift; cmd_update "$@" ;;
  backup) shift; cmd_backup "$@" ;;
  restore) shift; cmd_restore "$@" ;;
  logs) shift; cmd_logs "$@" ;;
  delete) shift; cmd_delete "$@" ;;
  *) sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
