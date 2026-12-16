#!/usr/bin/env bash
# Server Guru: set up, change, monitor, back up and audit an Ubuntu VPS from one Bash file.
# shellcheck disable=SC2120,SC2128,SC2178,SC2034  # names reused across functions; namerefs
# Run `sudo bash server-guru.sh` for the menu or `server-guru.sh help` for every command.
set -Eeuo pipefail
umask 077

GURU_VERSION=2.0.0
SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
ETC=/etc/server-guru
VAR=/var/lib/server-guru
CONF=$ETC/config
BIN=/usr/local/sbin/guru
LOG=/dev/null

YES=0; DRY=0; FORCE=0; JSON=0
CHANGE=''; CHANGE_N=0
ROLLBACK_ARMED=0; TX=''; UNIT=''
TEST_NAME=''; TEST_NET=''
TMPD=''; TUI=0; COLLECTOR=''; DIED=0; LAST_ERR=''; OUT=''; REPLY=''

# ───────────────────────────── 1. Output ─────────────────────────────

ui_init(){
  # C.UTF-8 gives parseable English output and character-based string lengths.
  export LC_ALL=C.UTF-8
  if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
    A=$'\e[36m' G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' B=$'\e[1m' D=$'\e[90m' INV=$'\e[7m' N=$'\e[0m'
  else A='' G='' Y='' R='' B='' D='' INV='' N=''; fi
  if [[ ${TERM:-} == linux || -n ${GURU_ASCII:-} ]]; then
    S_OK='+' S_WARN='!' S_BAD='x' S_OFF='-' S_FULL='#' S_EMPTY='.' S_LINE='-' S_PTR='>' S_DOWN='in' S_UP='out' S_DOT='|' S_ELL='~'
    SPARK=('_' '.' ':' '-' '=' '+' '*' '#')
  else
    S_OK='●' S_WARN='▲' S_BAD='✖' S_OFF='○' S_FULL='█' S_EMPTY='░' S_LINE='─' S_PTR='›' S_DOWN='↓' S_UP='↑' S_DOT='·' S_ELL='…'
    SPARK=(▁ ▂ ▃ ▄ ▅ ▆ ▇ █)
  fi
}
log(){ printf '%s [%s] %s\n' "$(date -Is)" "$$" "$*" >> "$LOG" 2>/dev/null || true; }
say(){ printf '%s\n' "$*"; }
note(){ printf '  %s\n' "$*"; log "$*"; }
ok(){ printf '  %s%s%s %s\n' "$G" "$S_OK" "$N" "$*"; log "OK $*"; }
warn(){ printf '  %s%s %s%s\n' "$Y" "$S_WARN" "$*" "$N" >&2; log "WARN $*"; }
die(){ DIED=1; printf '%s%s %s%s\n' "$R" "$S_BAD" "$*" "$N" >&2; log "ERROR $*"; exit 1; }
usage_die(){ DIED=1; printf '%s\n' "$*" >&2; exit 2; }
heading(){ printf '\n%s%s%s\n' "$B" "$*" "$N"; }
kv(){ printf '  %s%-22s%s %s\n' "$D" "$1" "$N" "$2"; }
quote(){ local s; printf -v s '%q ' "$@"; printf '%s' "${s% }"; }
have(){ command -v "$1" >/dev/null 2>&1; }
repeat(){ local s; printf -v s '%*s' "$2" ''; OUT=${s// /$1}; }
# Pad or truncate by characters; printf widths count bytes and break on UTF-8.
pad(){ local s=$1 w=$2; if ((${#s}>w)); then s=${s:0:w-1}$S_ELL; fi; printf -v OUT '%s%*s' "$s" $((w-${#s})) ''; }
hbytes(){
  local n=${1:-0} u=(B KB MB GB TB PB) i=0 r=0
  while ((n>=1024 && i<5)); do r=$(((n%1024)*10/1024)); n=$((n/1024)); i=$((i+1)); done
  if ((i && n<100)); then OUT="$n.$r ${u[i]}"; else OUT="$n ${u[i]}"; fi
}
hsecs(){ local s=$1 d h m; d=$((s/86400)); h=$((s%86400/3600)); m=$((s%3600/60)); if ((d)); then OUT="${d}d ${h}h"; elif ((h)); then OUT="${h}h ${m}m"; else OUT="${m}m"; fi; }
level_color(){ if (($1>=${3:-90})); then OUT=$R; elif (($1>=${2:-75})); then OUT=$Y; else OUT=$G; fi; }
bar(){ local p=$1 w=$2 f c; ((p>100)) && p=100; ((p<0)) && p=0; f=$(((p*w+50)/100)); level_color "$p"; c=$OUT; repeat "$S_FULL" "$f"; local a=$OUT; repeat "$S_EMPTY" $((w-f)); OUT="$c$a$D$OUT$N"; }
# spark MAX value... ; MAX 0 scales to the largest value.
spark(){
  local max=$1 v i s=''; shift
  if ((max==0)); then max=1; for v in "$@"; do ((v>max)) && max=$v; done; fi
  for v in "$@"; do i=$((v*7/max)); ((i>7)) && i=7; ((i<0)) && i=0; s+=${SPARK[i]}; done; OUT=$s
}
json_str(){ local s=$1; s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\r'/}; s=${s//$'\t'/\\t}; s=${s//[$'\001'-$'\037']/}; OUT="\"$s\""; }

# ───────────────────────────── 2. Input ──────────────────────────────

interactive(){ [[ -t 0 && -t 1 ]]; }
confirm(){
  local reply
  if ((YES || DRY)); then return 0; fi
  interactive || die "Confirmation needed: $1 (re-run with --yes to accept)"
  read -r -p "  $1 [y/N]: " reply || return 1
  [[ $reply =~ ^[Yy]([Ee][Ss])?$ ]]
}
confirm_typed(){ # For destructive actions. --yes alone is not enough.
  local reply
  if ((FORCE || DRY)); then return 0; fi
  interactive || die "$1 Re-run with --force to accept."
  warn "$1"; read -r -p "  Type $2 to continue: " reply || return 1
  [[ $reply == "$2" ]]
}
ask(){ local reply; interactive || die "Missing value: $1"; read -r -p "  $1${2:+ [$2]}: " reply || die 'Input closed.'; REPLY=${reply:-${2:-}}; }
# need VAR value prompt [default]: take the argument or ask for it.
need(){ if [[ -n $2 ]]; then printf -v "$1" '%s' "$2"; else ask "$3" "${4:-}"; [[ -n $REPLY ]] || die "Required: $3"; printf -v "$1" '%s' "$REPLY"; fi; }

valid_port(){ [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1>=1 && 10#$1<=65535)); }
valid_user(){ [[ $1 =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; }
valid_domain(){ [[ ${#1} -le 253 && $1 =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z][a-zA-Z0-9-]{0,61}[a-zA-Z0-9]$ ]]; }
valid_host(){ [[ ${#1} -le 253 && $1 =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ ]]; }
valid_ip(){
  local ip=$1 o IFS=.
  if [[ $ip == */* ]]; then local m=${ip#*/}; [[ $m =~ ^[0-9]{1,3}$ ]] || return 1; if [[ $ip == *:* ]]; then ((10#$m<=128)) || return 1; else ((10#$m<=32)) || return 1; fi; ip=${ip%%/*}; fi
  if [[ $ip == *:* ]]; then [[ $ip =~ ^[0-9a-fA-F:.]+$ && $ip =~ :.*: ]]; return; fi
  [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  for o in $ip; do ((10#$o<=255)) || return 1; done
}
valid_tz(){ [[ $1 != /* && $1 != *..* && -f /usr/share/zoneinfo/$1 ]]; }
valid_pubkey(){ # one bare public key line, no options prefix
  local key=$1 bits
  [[ $key != *$'\n'* && $key =~ ^(ssh-ed25519|sk-ssh-ed25519@openssh\.com|ecdsa-sha2-nistp(256|384|521)|ssh-rsa)\ [A-Za-z0-9+/]+=*(\ .*)?$ ]] || return 1
  bits=$(ssh-keygen -lf /dev/stdin <<< "$key" 2>/dev/null | awk '{print $1}') || return 1
  [[ $bits =~ ^[0-9]+$ ]] || return 1
  if [[ $key == ssh-rsa* ]]; then ((bits>=3072)); fi
}

# ─────────────────── 3. Execution, changes and undo ───────────────────

apt_do(){ DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 -o Acquire::Retries=5 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -o Dpkg::Options::=--force-confold "$@"; }
# run "title" cmd... : logged, with a spinner on a terminal. Output is shown on failure.
run(){
  local title=$1 pid rc=0 i=0 from frames='|/-\'; shift
  if ((DRY)); then printf '  %s[dry-run]%s %s: %s\n' "$D" "$N" "$title" "$(quote "$@")"; return 0; fi
  log "RUN $(quote "$@")"; from=$(wc -l < "$LOG")
  # Children get a normal umask and must not inherit the lock descriptor.
  ( umask 022; "$@" ) >> "$LOG" 2>&1 9>&- & pid=$!
  if [[ -t 1 ]]; then while kill -0 "$pid" 2>/dev/null; do printf '\r  %s%s%s %s ' "$A" "${frames:i%4:1}" "$N" "$title"; i=$((i+1)); sleep .15; done; printf '\r\e[K'; fi
  wait "$pid" || rc=$?
  if ((rc)); then
    printf '  %s%s %s (exit %s)%s\n' "$R" "$S_BAD" "$title" "$rc" "$N" >&2
    tail -n "+$((from+1))" "$LOG" | tail -n 25 | sed 's/^/    /' >&2; return "$rc"
  fi
  ok "$title"
}
# mut cmd... : a state-changing command whose output the operator should see.
mut(){ if ((DRY)); then printf '  %s[dry-run]%s %s\n' "$D" "$N" "$(quote "$@")"; return 0; fi; log "MUT $(quote "$@")"; "$@"; }

change_begin(){
  ((DRY)) && return 0
  CHANGE_N=$((CHANGE_N+1)); CHANGE=$VAR/changes/$(date +%Y%m%d-%H%M%S)-$$-$CHANGE_N
  mkdir -p "$CHANGE/files"; printf '%s\n' "$1" > "$CHANGE/title"; : > "$CHANGE/manifest"; : > "$CHANGE/reload"
}
change_reloads(){ ((DRY)) && return 0; grep -Fxq "$1" "$CHANGE/reload" || printf '%s\n' "$1" >> "$CHANGE/reload"; }
# Record a path before touching it: F = existed (copy kept), N = did not exist.
backup_file(){
  local f=$1; ((DRY)) && return 0
  [[ -n $CHANGE ]] || change_begin 'configuration change'
  if grep -Fxq -e "F $f" -e "N $f" "$CHANGE/manifest"; then return 0; fi
  if [[ -e $f || -L $f ]]; then mkdir -p "$CHANGE/files$(dirname "$f")"; cp -a "$f" "$CHANGE/files$f"; printf 'F %s\n' "$f" >> "$CHANGE/manifest"
  else printf 'N %s\n' "$f" >> "$CHANGE/manifest"; fi
}
# write_file DEST MODE < content : recorded, atomic.
write_file(){
  local dest=$1 mode=$2 tmp
  if ((DRY)); then printf '  %s[dry-run]%s write %s\n' "$D" "$N" "$dest"; sed 's/^/      /'; return 0; fi
  backup_file "$dest"; [[ -d $(dirname "$dest") ]] || install -d -m 755 "$(dirname "$dest")"
  tmp=$(mktemp "$(dirname "$dest")/.guru.XXXXXX"); cat > "$tmp"; chmod "$mode" "$tmp"; chown root:root "$tmp"; mv -fT "$tmp" "$dest"; log "WROTE $dest"
}
remove_file(){ if ((DRY)); then printf '  %s[dry-run]%s remove %s\n' "$D" "$N" "$1"; return 0; fi; backup_file "$1"; rm -f "$1"; log "REMOVED $1"; }
change_restore(){ # DIR : put every recorded path back
  local kind path rc=0
  while read -r kind path; do
    if [[ $kind == F ]]; then mkdir -p "$(dirname "$path")"; cp -a --remove-destination "$1/files$path" "$path" || rc=1; else rm -f "$path" || rc=1; fi
  done < <(tac "$1/manifest"); return "$rc"
}
change_abort(){ ((DRY)) && return 0; change_restore "$CHANGE" || warn 'Some files could not be restored.'; mv "$CHANGE" "$CHANGE.aborted"; CHANGE=''; }
reload_service(){
  case $1 in
    nginx) nginx -t >> "$LOG" 2>&1 && { systemctl reload nginx || systemctl restart nginx; } ;;
    docker) systemctl reset-failed docker 2>/dev/null; systemctl restart docker ;;
    fail2ban) systemctl restart fail2ban ;;
    systemd) systemctl daemon-reload ;;
    sysctl) if ! in_container; then sysctl -q --system; fi ;;
  esac
}
history_ids(){ [[ -d $VAR/changes ]] || return 0; local d; for d in "$VAR"/changes/*; do [[ -s $d/manifest && $d != *.aborted ]] && printf '%s\n' "${d##*/}"; done | sort -r; return 0; }
cmd_history(){
  local id ids n state; ids=$(history_ids)
  [[ -n $ids ]] || { say 'No recorded configuration changes yet.'; return 0; }
  while read -r id; do
    n=$(wc -l < "$VAR/changes/$id/manifest"); state=''; [[ -e $VAR/changes/$id/undone ]] && state="${D}(undone)$N"
    printf '  %s  %-44s %s file(s) %s\n' "$id" "$(<"$VAR/changes/$id/title")" "$n" "$state"
    if [[ ${1:-} == --files ]]; then sed 's/^F /      changed /; s/^N /      created /' "$VAR/changes/$id/manifest"; fi
  done <<< "$ids"
}
cmd_undo(){
  local id=${1:-} dir kind path other svc rc=0 newer=''
  if [[ -z $id ]]; then
    while read -r id; do [[ -n $id && ! -e $VAR/changes/$id/undone ]] && break; done < <(history_ids)
    [[ -n $id ]] || die 'Nothing to undo.'
  fi
  [[ $id =~ ^[0-9-]+$ && -s $VAR/changes/$id/manifest ]] || die "Unknown change: $id (see: guru history)"
  dir=$VAR/changes/$id; [[ ! -e $dir/undone ]] || die 'That change was already undone.'
  heading "Undo: $(<"$dir/title")"; sed 's/^F /  restore /; s/^N /  remove  /' "$dir/manifest"
  while read -r kind path; do
    while read -r other; do [[ $other > $id && ! -e $VAR/changes/$other/undone ]] && grep -Fxq -e "F $path" -e "N $path" "$VAR/changes/$other/manifest" && newer=$path; done < <(history_ids)
  done < "$dir/manifest"
  if [[ -n $newer ]]; then warn "$newer was changed again later; undoing this also discards the later edit."; fi
  confirm 'Restore these files?' || die 'Cancelled.'
  if ((DRY)); then return 0; fi
  change_begin "undo of: $(<"$dir/title")"
  while read -r kind path; do backup_file "$path"; done < "$dir/manifest"
  cp "$dir/reload" "$CHANGE/reload"; change_restore "$dir" || die 'Restore was incomplete.'
  while read -r svc; do run "Reload $svc" reload_service "$svc" || rc=1; done < "$dir/reload"
  if ((rc)); then change_abort; die 'A service rejected the restored files; the undo was reverted.'; fi
  touch "$dir/undone"; ok 'Change undone.'
}

conf_get(){ local line; if [[ -r $CONF ]]; then while IFS= read -r line; do if [[ $line == "$1="* ]]; then printf '%s' "${line#*=}"; return 0; fi; done < "$CONF"; fi; printf '%s' "${2:-}"; }
conf_set(){
  local key=$1 value=$2; [[ $key =~ ^[A-Z][A-Z0-9_]*$ && $value != *$'\n'* ]] || die 'Invalid setting.'
  if ((DRY)); then printf '  %s[dry-run]%s set %s\n' "$D" "$N" "$key"; return 0; fi
  mkdir -p "$ETC"; touch "$CONF"; chmod 600 "$CONF"; local tmp; tmp=$(mktemp "$ETC/.config.XXXXXX")
  { grep -v "^$key=" "$CONF" || true; if [[ -n $value ]]; then printf '%s=%s\n' "$key" "$value"; fi; } > "$tmp"; chmod 600 "$tmp"; mv -f "$tmp" "$CONF"
}
CONF_KEYS=(ALERT_CPU ALERT_MEM ALERT_DISK ALERT_CERT_DAYS ALERT_AFTER WATCH_SERVICES WATCH_URLS HISTORY_DAYS TELEGRAM_TOKEN TELEGRAM_CHAT TELEGRAM_API WEBHOOK_URL WEBHOOK_KIND NOTIFY_PROXY BACKUP_KEEP BACKUP_REMOTE)
cmd_config(){
  local k v
  case ${1:-list} in
    list) for k in "${CONF_KEYS[@]}"; do v=$(conf_get "$k"); case $k in *TOKEN|WEBHOOK_URL) [[ -n $v ]] && v='(set, hidden)';; esac; kv "$k" "${v:-${D}default$N}"; done ;;
    set) [[ $# -ge 2 && " ${CONF_KEYS[*]} " == *" $2 "* ]] || usage_die "Usage: guru config set KEY VALUE. Keys: ${CONF_KEYS[*]}"
         case $2 in ALERT_*|HISTORY_DAYS|BACKUP_KEEP) [[ ${3:-} =~ ^[1-9][0-9]{0,3}$ ]] || die "$2 must be a positive whole number.";; WEBHOOK_KIND) [[ ${3:-} =~ ^(json|slack|discord|ntfy)$ ]] || die 'Use json, slack, discord or ntfy.';; esac
         conf_set "$2" "${*:3}"; ok "$2 saved." ;;
    unset) [[ $# == 2 && " ${CONF_KEYS[*]} " == *" $2 "* ]] || usage_die 'Usage: guru config unset KEY'; conf_set "$2" ''; ok "$2 back to default." ;;
    *) usage_die 'Usage: guru config [list | set KEY VALUE | unset KEY]' ;;
  esac
}

cleanup(){
  local rc=$?; trap - EXIT ERR; set +e
  if ((TUI)); then printf '\e[?7h\e[?25h\e[?1049l'; stty "$TTY_SAVED" 2>/dev/null; fi
  if [[ -n $COLLECTOR ]]; then kill "$COLLECTOR" 2>/dev/null; wait "$COLLECTOR" 2>/dev/null; fi
  if [[ -n $TEST_NAME ]]; then docker rm -f "$TEST_NAME" >> "$LOG" 2>&1; fi
  if [[ -n $TEST_NET ]]; then docker network rm "$TEST_NET" >> "$LOG" 2>&1; fi
  if ((ROLLBACK_ARMED)); then
    warn 'SSH change not confirmed; restoring the previous SSH and firewall configuration.'
    if bash "$TX/rollback.sh" >> "$LOG" 2>&1; then systemctl stop "$UNIT.timer" 2>/dev/null; ok 'Previous SSH configuration restored.'
    else warn 'Immediate rollback failed. The scheduled rollback is still armed; use the provider console if needed.'; fi
  fi
  [[ -n $TMPD ]] && rm -rf "$TMPD"
  if ((rc && !DIED && rc<126)) && [[ -n $LAST_ERR ]]; then printf '%s%s Stopped: %s%s\n' "$R" "$S_BAD" "$LAST_ERR" "$N" >&2; fi
  if ((rc==1 && DIED<2)) && [[ $LOG != /dev/null && -n $LAST_ERR ]]; then printf '  Log: %s\n' "$LOG" >&2; fi
  exit "$rc"
}
tmpd(){ [[ -n $TMPD ]] || TMPD=$(mktemp -d /tmp/guru.XXXXXX); }

# ─────────────────────────── 4. System facts ──────────────────────────

is_active(){ systemctl is-active --quiet "$1" 2>/dev/null; }
unit_exists(){ [[ $(systemctl show -p LoadState --value "$1" 2>/dev/null) == loaded ]]; }
in_container(){ systemd-detect-virt -cq 2>/dev/null; }
pkg_installed(){ [[ $(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null) == installed ]]; }
# Captured first: `cmd | grep -q` under pipefail can fail from SIGPIPE even on a match.
listen(){ local l; l=$(ss -H -lnt "sport = :$1" 2>/dev/null); [[ -n $l ]]; }
wait_listen(){ local i; for i in {1..20}; do if listen "$1"; then return 0; fi; sleep .25; done; return 1; }
ufw_active(){ local s; have ufw || return 1; s=$(ufw status 2>/dev/null) || return 1; [[ $s == 'Status: active'* ]]; }
probe(){ curl -fsSL --connect-timeout 8 --max-time 20 -o /dev/null "$1" 2>/dev/null; }
http_code(){ curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 "$1" 2>/dev/null || true; }
public_ifaces(){ local n; for n in /sys/class/net/*; do n=${n##*/}; case $n in lo|docker*|br-*|veth*|virbr*|cni*|flannel*|ifb*|dummy*|tunl*|sit*|gre*|erspan*|ip6*|ip_vti*) ;; *) printf '%s\n' "$n";; esac; done; }
local_ip(){ ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}' || true; }
login_users(){ awk -F: '($3==0 || ($3>=1000 && $3<60000)) && $7 !~ /(nologin|false|sync)$/ {print $1}' /etc/passwd; }
user_home(){ getent passwd "$1" | cut -d: -f6; }
is_sudoer(){ local g; [[ $(id -u "$1") == 0 ]] && return 0; g=$(id -nG "$1"); [[ " $g " == *' sudo '* ]]; }
key_count(){ local f; f=$(user_home "$1")/.ssh/authorized_keys; if [[ -r $f ]]; then grep -cE '^[^#[:space:]]' "$f" || true; else echo 0; fi; }
updates_pending(){ # sets UPD_ALL UPD_SEC
  local s; s=$(apt-get -s -o Debug::NoLocking=true upgrade 2>/dev/null | grep '^Inst' || true)
  UPD_ALL=0; UPD_SEC=0; if [[ -n $s ]]; then UPD_ALL=$(wc -l <<< "$s"); UPD_SEC=$(grep -c -- '-security' <<< "$s" || true); fi
}
cert_rows(){ # name <tab> days left
  local d end now; now=$(date +%s)
  for d in /etc/letsencrypt/live/*/cert.pem; do [[ -r $d ]] || continue; end=$(openssl x509 -enddate -noout -in "$d" 2>/dev/null) || continue; d=${d%/cert.pem}; printf '%s\t%s\n' "${d##*/}" $((($(date -d "${end#*=}" +%s)-now)/86400)); done
}
need_systemd(){ [[ -d /run/systemd/system ]] || die 'This server is not running systemd.'; }
need_supported(){
  local ID='' VERSION_ID='' PRETTY_NAME=''; . /etc/os-release
  case $ID:$VERSION_ID in ubuntu:22.04|ubuntu:24.04|ubuntu:26.04) ;; ubuntu:*|debian:*) warn "$PRETTY_NAME is untested; Ubuntu 22.04, 24.04 and 26.04 are supported."; confirm 'Continue anyway?' || die 'Cancelled.';; *) die "${PRETTY_NAME:-This system} is not supported. Server Guru changes Ubuntu LTS servers only.";; esac
}
need_lock(){ ((DRY)) && return 0; have flock || die 'flock is required.'; exec 9>/run/server-guru.lock; flock -n 9 || die 'Another Server Guru change is running.'; }
apt_refresh(){ run 'Refresh package lists' apt_do -o APT::Update::Error-Mode=any update; }
ensure_pkg(){
  local p missing=(); for p in "$@"; do pkg_installed "$p" || missing+=("$p"); done
  ((${#missing[@]})) || return 0
  if [[ -z $(find /var/lib/apt/lists -maxdepth 1 -name '*Packages*' -mmin -1440 -print -quit 2>/dev/null) ]]; then apt_refresh || return 1; fi
  run "Install ${missing[*]}" apt_do install -y "${missing[@]}"
}

# ───────────────────────────── 5. System ─────────────────────────────

BASE_PKGS=(sudo curl wget git nano vim htop btop unzip zip tree ncdu ca-certificates gnupg dnsutils rsync jq openssl ufw fail2ban python3-systemd unattended-upgrades)
sys_info(){
  local PRETTY_NAME='' up _ a b c; . /etc/os-release; read -r up _ < /proc/uptime; read -r a b c _ < /proc/loadavg
  hsecs "${up%.*}"; heading "$(hostname)"; kv OS "$PRETTY_NAME, kernel $(uname -r)"; kv Uptime "$OUT"; kv Load "$a $b $c on $(nproc) CPU(s)"
  kv Virtualization "$(systemd-detect-virt 2>/dev/null || true)"; kv 'Local IP' "$(local_ip)"; kv Timezone "$(timedatectl show -p Timezone --value 2>/dev/null || true)"
  kv 'Clock synchronized' "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
  read_mem; hbytes $((MEM_USED*1024)); a=$OUT; hbytes $((MEM_TOTAL*1024)); kv Memory "$a of $OUT"
  kv 'Disk /' "$(df -hP / | awk 'NR==2{print $3" of "$2" ("$5")"}')"
}
auto_updates_on(){
  ensure_pkg unattended-upgrades
  write_file /etc/apt/apt.conf.d/20auto-upgrades 644 <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
CONF
  if [[ -e /etc/apt/apt.conf.d/99-vps-bootstrap ]]; then remove_file /etc/apt/apt.conf.d/99-vps-bootstrap; fi
  write_file /etc/apt/apt.conf.d/99-server-guru 644 <<'CONF'
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
CONF
  run 'Enable APT timers' systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
}
set_hostname(){
  valid_host "$1" && ((${#1}<=63)) || die 'Invalid hostname.'
  backup_file /etc/hosts; run "Set hostname to $1" hostnamectl set-hostname "$1"
  # Only the conventional 127.0.1.1 entry is touched; provider addresses stay as they are.
  if grep -Eq '^127\.0\.1\.1[[:space:]]' /etc/hosts; then sed -E "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 $1/" /etc/hosts; else cat /etc/hosts; printf '127.0.1.1 %s\n' "$1"; fi > "$TMPD/hosts"
  mut cp "$TMPD/hosts" /etc/hosts
  if [[ -d /etc/cloud ]]; then note 'cloud-init is present and may reset the hostname on reboot (preserve_hostname).'; fi
}
apt_mirror_set(){
  local url=${1%/} f files=(); [[ $url =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?(/[a-zA-Z0-9._-]+)*$ ]] || die 'Expected an HTTPS mirror URL.'
  [[ $(dpkg --print-architecture) == amd64 || $(dpkg --print-architecture) == i386 ]] || warn 'This CPU uses ports.ubuntu.com, which archive mirrors do not carry; those sources stay unchanged.'
  change_begin "APT mirror: $url"
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; do [[ -f $f ]] && files+=("$f"); done
  for f in "${files[@]}"; do
    sed -E "s#https?://([a-z0-9.-]+\.)?archive\.ubuntu\.com/ubuntu/?#$url#g; s#https?://security\.ubuntu\.com/ubuntu/?#$url#g" "$f" > "$TMPD/src"
    if ! cmp -s "$TMPD/src" "$f"; then write_file "$f" 644 < "$TMPD/src"; fi
  done
  if ((!DRY)) && [[ ! -s $CHANGE/manifest ]]; then rm -rf "$CHANGE"; CHANGE=''; warn 'No official Ubuntu archive URLs found; nothing changed.'; return 0; fi
  if ! apt_refresh; then change_abort; die 'Mirror validation failed; original APT sources restored.'; fi
}
cmd_system(){
  local sub=${1:-info} v; shift || true
  case $sub in
    info) sys_info ;;
    update) need_lock; apt_refresh; updates_pending; say "  $UPD_ALL update(s) available, $UPD_SEC security." ;;
    upgrade) need_lock; apt_refresh; updates_pending; say "  $UPD_ALL update(s), $UPD_SEC security."
      if ((UPD_ALL==0)); then ok 'System is up to date.'; return 0; fi
      confirm 'Install them now?' || die 'Cancelled.'; run 'Upgrade packages' apt_do upgrade -y
      if [[ -f /run/reboot-required ]]; then warn 'A reboot is required to finish.'; fi ;;
    auto-updates)
      need_lock
      case ${1:-} in
        on) change_begin 'automatic security updates on'; auto_updates_on ;;
        off) change_begin 'automatic security updates off'; write_file /etc/apt/apt.conf.d/20auto-upgrades 644 <<< $'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "0";' ;;
        *) usage_die 'Usage: guru system auto-updates on|off' ;;
      esac ;;
    hostname) need v "${1:-}" 'New hostname'; need_lock; change_begin "hostname: $v"; set_hostname "$v" ;;
    timezone) need v "${1:-}" 'Timezone' UTC; valid_tz "$v" || die 'Unknown timezone.'; need_lock; run "Set timezone to $v" timedatectl set-timezone "$v" ;;
    apt-mirror) need v "${1:-}" 'Mirror URL' https://mirror.mihanwebhost.com/ubuntu; need_lock; apt_mirror_set "$v" ;;
    clean)
      need_lock; confirm 'Remove unused packages, the APT cache and journal logs over 500 MB?' || die 'Cancelled.'
      run 'Remove unused packages' apt_do autoremove -y; run 'Clear APT cache' apt_do clean; run 'Trim journal to 500 MB' journalctl --vacuum-size=500M; df -h / ;;
    reboot) if [[ -n $(systemctl list-timers --no-legend 'guru-ssh-rollback-*' 2>/dev/null) ]]; then die 'An SSH rollback timer is armed. Finish that change first.'; fi
      confirm_typed "This restarts $(hostname) and disconnects everyone." REBOOT || die 'Cancelled.'; mut systemctl reboot ;;
    *) usage_die 'Usage: guru system info|update|upgrade|auto-updates on|off|hostname NAME|timezone TZ|apt-mirror URL|clean|reboot' ;;
  esac
}
cmd_service(){
  local sub=${1:-list} unit=${2:-}
  case $sub in
    list) systemctl list-units --type=service --state=running --no-pager --no-legend --plain | awk '{printf "  %-38s %s\n",$1,substr($0,index($0,$5))}'; heading 'Failed units'; systemctl --failed --no-legend --plain --no-pager | sed 's/^/  /' ;;
    status|start|stop|restart|reload|enable|disable|logs)
      need unit "$unit" 'Service name'; [[ $unit =~ ^[a-zA-Z0-9@:._-]+$ && $unit != -* ]] || die 'Invalid unit name.'; unit_exists "$unit" || die "No such unit: $unit"
      case $sub in
        status) systemctl status --no-pager "$unit" || true ;;
        logs) journalctl -u "$unit" -n "${3:-80}" --no-pager ;;
        stop|disable) if [[ $unit =~ ^sshd?(\.(service|socket))?$ ]]; then die 'Refusing to stop SSH; that would lock you out.'; fi
          confirm "${sub^} $unit?" || die 'Cancelled.'; run "${sub^} $unit" systemctl "$sub" "$unit" ;;
        *) run "${sub^} $unit" systemctl "$sub" "$unit" ;;
      esac ;;
    *) usage_die 'Usage: guru service list | status|start|stop|restart|reload|enable|disable|logs UNIT' ;;
  esac
}
cmd_swap(){
  local file=/swapfile-guru size kb free
  case ${1:-status} in
    status) swapon --show || true; kv Swappiness "$(</proc/sys/vm/swappiness)" ;;
    set)
      need size "${2:-}" 'Swap size (for example 2G)' 2G; [[ $size =~ ^([1-9][0-9]{0,4})([MmGg])$ ]] || die 'Use a size such as 512M or 2G.'
      kb=$((BASH_REMATCH[1]*1024)); if [[ ${BASH_REMATCH[2]} == [Gg] ]]; then kb=$((kb*1024)); fi
      if in_container; then die 'This is a container VPS; the host controls swap.'; fi
      need_lock; free=$(df -Pk / | awk 'NR==2{print $4}'); if [[ -f $file ]]; then free=$((free+$(stat -c %s "$file")/1024)); fi
      ((free-kb>1048576)) || die 'That would leave less than 1 GB free on /.'
      confirm "Create a ${size^^} swap file at $file?" || die 'Cancelled.'
      change_begin "swap ${size^^}"
      if [[ -f $file ]]; then mut swapoff "$file" || true; mut rm -f "$file"; fi
      if ((!DRY)) && [[ $(stat -f -c %T /) == btrfs ]]; then touch "$file"; chattr +C "$file"; fi
      run 'Allocate swap file' dd if=/dev/zero of="$file" bs=1M count=$((kb/1024)) status=none
      mut chmod 600 "$file"; run 'Format swap' mkswap "$file"; run 'Enable swap' swapon "$file"
      { grep -v "^$file " /etc/fstab || true; printf '%s none swap sw 0 0\n' "$file"; } > "$TMPD/fstab"; write_file /etc/fstab 644 < "$TMPD/fstab"
      write_file /etc/sysctl.d/98-server-guru-swap.conf 644 <<< 'vm.swappiness = 10'; run 'Apply swappiness' sysctl -q -p /etc/sysctl.d/98-server-guru-swap.conf ;;
    remove)
      [[ -f $file ]] || die "Only swap created by Server Guru ($file) can be removed."
      confirm "Disable and delete $file?" || die 'Cancelled.'; need_lock; change_begin 'swap removed'
      if grep -q "^$file " /proc/swaps; then run 'Disable swap' swapoff "$file"; fi
      { grep -v "^$file " /etc/fstab || true; } > "$TMPD/fstab"; write_file /etc/fstab 644 < "$TMPD/fstab"; remove_file /etc/sysctl.d/98-server-guru-swap.conf; mut rm -f "$file"; ok 'Swap removed.' ;;
    *) usage_die 'Usage: guru swap status | set SIZE | remove' ;;
  esac
}
cmd_tune(){
  local f=/etc/sysctl.d/99-server-guru.conf k v cur
  case ${1:-status} in
    status) for k in net.ipv4.tcp_congestion_control net.core.default_qdisc net.core.somaxconn net.ipv4.tcp_syncookies net.ipv4.conf.all.rp_filter net.ipv4.conf.all.accept_redirects kernel.dmesg_restrict fs.protected_hardlinks; do cur=$(sysctl -n "$k" 2>/dev/null || echo n/a); pad "$k" 38; printf '  %s%s%s %s\n' "$D" "$OUT" "$N" "$cur"; done; if [[ -f $f ]]; then note "Managed file: $f"; fi ;;
    apply)
      if in_container; then die 'This is a container VPS; the host controls kernel settings.'; fi
      confirm 'Apply network (BBR) and kernel hardening settings?' || die 'Cancelled.'; need_lock; change_begin 'kernel tuning'; change_reloads sysctl
      write_file "$f" 644 <<'CONF'
# Managed by Server Guru. Remove with: guru tune remove
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_syncookies = 1
# Loose reverse-path filtering keeps Docker and multi-homed routing working.
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.all.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 1
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
CONF
      if ! run 'Apply settings' sysctl -q -p "$f"; then change_abort; run 'Reload previous settings' sysctl -q --system || true; die 'The kernel rejected a setting; file removed.'; fi ;;
    remove) [[ -f $f ]] || die 'No Server Guru tuning is applied.'; need_lock; change_begin 'kernel tuning removed'; remove_file "$f"; ok 'Removed. Running values reset at the next reboot.' ;;
    *) usage_die 'Usage: guru tune status|apply|remove' ;;
  esac
}

# ───────────────────────────── 6. Users ──────────────────────────────

authorized_file(){ # USER : sets KEYFILE after refusing unsafe paths
  local h; h=$(user_home "$1"); [[ -n $h && -d $h && ! -L $h && ! -L $h/.ssh && ! -L $h/.ssh/authorized_keys ]] || die "Unexpected home or SSH path for $1."
  [[ $1 == root || $h == /home/* ]] || die "Unexpected home directory for $1: $h"; KEYFILE=$h/.ssh/authorized_keys
}
key_add(){ # USER PUBKEY
  local user=$1 key=$2 group; valid_pubkey "$key" || die 'Not an accepted public key (Ed25519, ECDSA, or RSA of 3072 bits or more). Never paste a private key.'
  authorized_file "$user"; group=$(id -gn "$user")
  if [[ -f $KEYFILE ]] && grep -Fq -- "$(awk '{print $2}' <<< "$key")" "$KEYFILE"; then ok "$user already has this key."; return 0; fi
  if ((DRY)); then note "[dry-run] add key to $KEYFILE"; return 0; fi
  install -d -m 700 -o "$user" -g "$group" "${KEYFILE%/*}"; backup_file "$KEYFILE"; touch "$KEYFILE"
  if [[ -s $KEYFILE && -n $(tail -c1 "$KEYFILE") ]]; then printf '\n' >> "$KEYFILE"; fi
  printf '%s\n' "$key" >> "$KEYFILE"; chmod 600 "$KEYFILE"; chown "$user:$group" "$KEYFILE"; ok "Key added for $user."
}
user_end_sessions(){ local i; loginctl terminate-user "$1" 2>/dev/null || true; for i in {1..20}; do pgrep -u "$1" >/dev/null || return 0; if ((i==8)); then pkill -KILL -u "$1" || true; fi; sleep .5; done; return 1; }
user_create(){ if id "$1" >/dev/null 2>&1; then return 0; fi; mut adduser --disabled-password --gecos '' "$1"; }
cmd_user(){
  local sub=${1:-list} user=${2:-} u a sudo_f dock last pw key=''; (($#<2)) && shift $# || shift 2
  case $sub in
    list)
      printf '  %s%-18s %-6s %-5s %-7s %-5s %-9s %s%s\n' "$D" USER UID SUDO DOCKER KEYS PASSWORD 'LAST LOGIN' "$N"
      while read -r u; do
        if is_sudoer "$u"; then sudo_f=yes; else sudo_f=-; fi; a=$(id -nG "$u"); if [[ " $a " == *' docker '* ]]; then dock=yes; else dock=-; fi
        case $(passwd -S "$u" 2>/dev/null | awk '{print $2}') in P) pw='set';; L) pw=locked;; NP) pw=EMPTY;; *) pw='?';; esac
        last=$( (lastlog -u "$u" 2>/dev/null || true) | awk 'NR==2 && !/Never/ {print $(NF-4),$(NF-3),$(NF-2),$NF}')
        printf '  %-18s %-6s %-5s %-7s %-5s %-9s %s\n' "$u" "$(id -u "$u")" "$sudo_f" "$dock" "$(key_count "$u")" "$pw" "${last:--}"
      done < <(login_users) ;;
    add)
      need user "$user" 'Username' deploy; valid_user "$user" || die 'Invalid username.'; ! id "$user" >/dev/null 2>&1 || die "$user already exists."
      a=" $* "; while (($#)); do case $1 in --sudo|--docker|--no-password) shift;; --key) key=${2:-}; valid_pubkey "$key" || die 'Invalid public key.'; shift 2;; *) usage_die "Unknown option: $1";; esac; done
      need_lock; change_begin "SSH keys for $user"; user_create "$user"
      if [[ $a == *' --sudo '* ]]; then mut usermod -aG sudo "$user"; fi
      if [[ $a == *' --docker '* ]]; then getent group docker >/dev/null || die 'Docker is not installed.'; mut usermod -aG docker "$user"; fi
      if ((DRY)); then return 0; fi
      if [[ -n $key ]]; then key_add "$user" "$key"; fi
      if [[ $a != *' --no-password '* ]] && interactive; then say "  Set a password for $user (needed for sudo):"; passwd "$user"; fi
      ok "User $user created."; ssh_load; if [[ -n $SSH_ALLOW && " $SSH_ALLOW " != *" $user "* ]]; then warn "SSH only admits: $SSH_ALLOW. To let $user in: guru ssh allow $user"; fi ;;
    delete|passwd|lock|unlock|sudo|docker)
      need user "$user" 'Username'; id "$user" >/dev/null 2>&1 || die "No such user: $user"
      [[ $user != root || $sub == passwd ]] || die 'Refusing to change root this way.'
      if [[ $sub =~ ^(delete|lock)$ || "$sub ${1:-}" == 'sudo off' ]]; then
        [[ $user != "${SUDO_USER:-}" ]] || die "You are logged in as $user; use another account."
        a=0; while read -r u; do if [[ $u != "$user" && $u != root && $(key_count "$u") -gt 0 ]] && is_sudoer "$u"; then a=1; fi; done < <(login_users)
        ssh_load; if is_sudoer "$user" && ((!a)) && [[ $SSH_ROOT == no ]]; then die "$user is the last sudo user with an SSH key and root SSH login is off; this would lock you out."; fi
      fi
      need_lock
      case $sub in
        passwd) mut passwd "$user" ;;
        lock) run "Lock $user" usermod -L -e 1 "$user" ;;
        unlock) run "Unlock $user" usermod -e '' "$user"; mut passwd -u "$user" || warn "$user has no password; set one with: guru user passwd $user" ;;
        sudo|docker) case ${1:-} in on) getent group "$sub" >/dev/null || die "Group $sub does not exist."; if [[ $sub == docker ]]; then warn 'Docker access is equivalent to root.'; fi; run "Add $user to $sub" usermod -aG "$sub" "$user";; off) run "Remove $user from $sub" gpasswd -d "$user" "$sub";; *) usage_die "Usage: guru user $sub USER on|off";; esac ;;
        delete)
          confirm_typed "This deletes $user$([[ ${1:-} == --home ]] && echo ' and their home directory')." "$user" || die 'Cancelled.'
          if pgrep -u "$user" >/dev/null; then run "End sessions of $user" user_end_sessions "$user"; fi
          if [[ ${1:-} == --home ]]; then run "Delete $user and home" deluser --remove-home "$user"; else run "Delete $user" deluser "$user"; note "Home directory kept: /home/$user"; fi ;;
      esac ;;
    *) usage_die 'Usage: guru user list | add NAME [--sudo] [--docker] [--key "ssh-ed25519 ..."] [--no-password] | delete NAME [--home] | passwd|lock|unlock NAME | sudo|docker NAME on|off' ;;
  esac
}

# ────────────────────────────── 7. SSH ───────────────────────────────

SSHD_D=/etc/ssh/sshd_config.d; SSHD_OURS=$SSHD_D/00-server-guru.conf
SSHD_V1=$SSHD_D/00-vps-bootstrap.conf   # written by vps-bootstrap.sh 1.0.0; adopted on the first change
ssh_load(){ # sets SSH_EFF SSH_PORTS SSH_ALLOW SSH_ROOT SSH_PASS
  have sshd || die 'OpenSSH server is not installed.'
  # Socket-activated sshd has no runtime directory until the first login, and sshd -t needs it.
  [[ -d /run/sshd ]] || install -d -m 755 /run/sshd 2>/dev/null || true
  SSH_EFF=$(sshd -T 2>/dev/null) || die 'The SSH server configuration is invalid. Check: sshd -t'
  SSH_PORTS=$(awk '$1=="port"{print $2}' <<< "$SSH_EFF" | xargs); SSH_ALLOW=$(awk '$1=="allowusers"{$1="";print}' <<< "$SSH_EFF" | xargs)
  SSH_ROOT=$(ssh_get permitrootlogin); SSH_PASS=$(ssh_get passwordauthentication)
}
ssh_get(){ awk -v k="$1" '$1==k{$1="";sub(/^ /,"");print;exit}' <<< "$SSH_EFF"; }
ssh_managed(){ if [[ -f $SSHD_OURS ]]; then cat "$SSHD_OURS"; elif [[ -f $SSHD_V1 ]]; then cat "$SSHD_V1"; fi; }
ssh_hardened_body(){ # ROOTPOLICY USERS
  cat <<CONF
PermitRootLogin $1
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
PermitEmptyPasswords no
StrictModes yes
AllowUsers $2
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
AllowAgentForwarding no
PermitTunnel no
AllowTcpForwarding yes
GatewayPorts no
ClientAliveInterval 300
ClientAliveCountMax 2
LogLevel VERBOSE
CONF
}
ssh_apply(){ # systemd refuses a sixth start within 10 seconds, so clear its counter first
  sshd -t && systemctl daemon-reload || return 1; systemctl reset-failed ssh.socket ssh.service 2>/dev/null || true
  if is_active ssh.socket; then systemctl restart ssh.socket ssh.service; else systemctl restart ssh.service; fi
}
# Comment out global (pre-Match) uses of a cumulative directive in files we do not own.
ssh_neutralize(){
  local key=$1 f
  for f in /etc/ssh/sshd_config "$SSHD_D"/*.conf; do
    [[ -f $f && $f != "$SSHD_OURS" ]] || continue
    awk -v k="$key" '{l=tolower($0)} l ~ /^[ \t]*match[ \t]/{m=1} !m && l ~ ("^[ \t]*" k "[ \t=]"){print "#server-guru# " $0; next} {print}' "$f" > "$TMPD/sshd"
    if ! cmp -s "$TMPD/sshd" "$f"; then cat "$TMPD/sshd" > "$f"; fi
  done
}
ssh_write(){ # PORTS BODY
  local p; { echo '# Managed by Server Guru. Change with: guru ssh'; for p in $1; do echo "Port $p"; done; printf '%s\n' "$2"; } > "$TMPD/ours"
  rm -f "$SSHD_V1"; ssh_neutralize port; if grep -q '^AllowUsers ' <<< "$2"; then ssh_neutralize allowusers; fi
  install -m 644 -o root -g root "$TMPD/ours" "$SSHD_OURS"
}
ssh_check(){ # PORTS BODY : the effective configuration must match what was written
  local line key want got; sshd -t || return 1; ssh_load
  [[ $(tr ' ' '\n' <<< "$SSH_PORTS" | sort -n | xargs) == $(tr ' ' '\n' <<< "$1" | sort -n | xargs) ]] || { warn "Effective SSH ports are '$SSH_PORTS', expected '$1'."; return 1; }
  while read -r line; do
    [[ -n $line && $line != \#* ]] || continue; key=${line%% *}; key=${key,,}; want=${line#* }
    if [[ $key == allowusers ]]; then got=$SSH_ALLOW; else got=$(ssh_get "$key"); fi
    [[ $key == permitrootlogin && $got == without-password ]] && got=prohibit-password
    [[ ${got,,} == "${want,,}" ]] || { warn "Effective SSH setting '$key' is '$got', expected '$want'."; return 1; }
  done <<< "$2"
}
ufw_drop_ssh(){ # remove the general allow rules for an old SSH port
  local p=$1 r; for r in "allow $p/tcp" "allow $p" "limit $p/tcp"; do ufw --force delete $r >> "$LOG" 2>&1 || true; done
  if [[ $p == 22 ]]; then for r in 'allow OpenSSH' 'limit OpenSSH'; do ufw --force delete $r >> "$LOG" 2>&1 || true; done; fi
}
# By precise time, not by journal cursor: cursors lose their place when the journal rotates (systemd 249).
ssh_journal_since(){ journalctl --sync 2>/dev/null || true; { journalctl -q --since "@${1%.*}" -t sshd -t sshd-session -o short-unix 2>/dev/null || true; } | awk -v t="$1" '$1+0>=t+0{sub(/^[^ ]+ [^ ]+ [^ ]+ /,""); print}'; }
login_seen(){ # USER PORT < journal : an accepted login that did not arrive on another port
  awk -v u="$1" -v p="$2" '$1=="Connection" && $2=="from" && $6=="on"{on[$3" "$5]=$9} $1=="Accepted" && $4==u{k=$6" "$8; if(!(k in on) || on[k]==p) ok=1} END{exit !ok}'
}
verify_login(){ # PORT USER SINCE MESSAGE
  local port=$1 user=$2 since=$3 answer j host; host=${GURU_HOST:-$(local_ip)}
  printf '\n  %s%s%s\n' "$Y" "$4" "$N"
  printf '  Open a NEW terminal on your own computer and keep this one open:\n\n    ssh -p %s -o ControlMaster=no -o ControlPath=none %s@%s\n    sudo whoami\n\n' "$port" "$user" "${host:-SERVER_IP}"
  printf '  Add -i ~/.ssh/YOUR_KEY if your key has a custom name.\n'
  if ! read -r -t 240 -p '  Type VERIFIED only after that login works: ' answer; then printf '\n'; die 'Verification timed out.'; fi
  [[ $answer == VERIFIED ]] || die 'SSH change not verified.'
  # A typed word is easy to get wrong, so look for the login itself.
  j=$(ssh_journal_since "$since")
  if ! login_seen "$user" "$port" <<< "$j"; then
    warn "No new SSH login by $user on port $port appears in the system journal."
    read -r -t 120 -p '  Type FORCE to keep the change anyway, or Enter to roll back: ' answer || true; [[ $answer == FORCE ]] || die 'No login was seen; rolling back.'
  else ok "Login by $user confirmed in the system journal."; fi
  [[ ! -e $TX/rollback-started ]] || die 'The rollback timer already fired.'
}
# ssh_tx NEWPORT BODY USER : apply under an independent rollback timer, verify from outside, commit.
# UFW_SETUP=1 also enables the firewall inside the same transaction.
ssh_tx(){
  local port=$1 body=$2 user=$3 old p moved=0 since; ssh_load; old=$SSH_PORTS
  [[ $old == "$port" ]] || moved=1
  if ((DRY)); then heading 'SSH plan (dry run)'; kv 'Ports now' "$old"; kv 'Port after' "$port"; kv 'Login to verify' "$user"; sed 's/^/      /' <<< "$body"; note 'A real run arms a 12-minute rollback and asks you to verify from a second terminal.'; return 0; fi
  interactive || die 'SSH changes need a real terminal, because you must verify a second login.'
  if ((moved)); then
    for p in $port; do [[ " $old " == *" $p "* ]] || ! listen "$p" || die "Port $p is already in use."; done
    warn "Allow TCP $port in your provider's firewall now, if it has one. Keep port ${old// /, } open there until this finishes."
  fi
  warn 'Do not reboot until this change is committed. Keep the provider console at hand.'
  confirm 'Ready to change SSH?' || die 'Cancelled.'
  TX=$VAR/ssh/$(date +%Y%m%d-%H%M%S)-$$; mkdir -p "$TX"; cp -a /etc/ssh "$TX/ssh"
  if have ufw; then cp -a /etc/ufw "$TX/ufw"; cp -a /etc/default/ufw "$TX/ufw-default"; fi
  if ufw_active; then echo active; else echo inactive; fi > "$TX/ufw-state"
  cat > "$TX/rollback.sh" <<'ROLLBACK'
#!/usr/bin/env bash
# Restores SSH and UFW. Runs from the installer or, independently, from a systemd timer.
set -uo pipefail
S=$(cd -- "$(dirname -- "$0")" && pwd) || exit 1
exec 8>"$S/lock"; flock 8 || exit 1
[[ ! -e $S/committed && ! -e $S/rolled-back ]] || exit 0
touch "$S/rollback-started" || exit 1
rc=0
rm -f /etc/ssh/sshd_config.d/*.conf || rc=1
cp -a "$S/ssh/." /etc/ssh/ || rc=1
if [[ -d $S/ufw ]]; then
  ufw --force disable || rc=1
  cp -a "$S/ufw/." /etc/ufw/ || rc=1
  cp -a "$S/ufw-default" /etc/default/ufw || rc=1
  if [[ $(<"$S/ufw-state") == active ]]; then ufw --force enable || rc=1; fi
fi
# Recover SSH even if the firewall step failed.
[[ -d /run/sshd ]] || install -d -m 755 /run/sshd
if sshd -t; then
  systemctl daemon-reload || rc=1
  units=(ssh.service); if systemctl is-active --quiet ssh.socket || systemctl is-enabled --quiet ssh.socket 2>/dev/null; then units=(ssh.socket ssh.service); fi
  up=0
  for _ in 1 2 3 4 5; do
    systemctl reset-failed "${units[@]}" 2>/dev/null
    if systemctl restart "${units[@]}"; then up=1; break; fi; sleep 3
  done
  ((up)) || rc=1
else rc=1; fi
((rc)) || touch "$S/rolled-back"
exit "$rc"
ROLLBACK
  UNIT=guru-ssh-rollback-${TX##*/}
  systemd-run --unit="$UNIT" --on-active="${GURU_ROLLBACK_AFTER:-12min}" --timer-property=AccuracySec=1s /bin/bash "$TX/rollback.sh" >> "$LOG" 2>&1 9>&- || die 'Could not arm the rollback timer; nothing was changed.'
  ROLLBACK_ARMED=1; ok 'Independent 12-minute rollback armed.'
  if ((${UFW_SETUP:-0})); then
    for p in $old "$port"; do ufw allow "$p/tcp" comment SSH >> "$LOG" 2>&1; done
    if ! ufw_active; then
      ufw default deny incoming >> "$LOG" 2>&1; ufw default allow outgoing >> "$LOG" 2>&1; ufw default deny routed >> "$LOG" 2>&1
      sed -i 's/^IPV6=.*/IPV6=yes/' /etc/default/ufw; ufw logging low >> "$LOG" 2>&1; ufw --force enable >> "$LOG" 2>&1
    fi
    ufw_active || die 'The firewall did not start.'; ok 'Firewall active.'
  elif ufw_active; then ufw allow "$port/tcp" comment SSH >> "$LOG" 2>&1; fi
  p=$port; if ((moved)); then p="$old $port"; p=$(tr ' ' '\n' <<< "$p" | sort -nu | xargs); fi
  ssh_write "$p" "$body"; ssh_check "$p" "$body" || die 'The new SSH configuration did not take effect.'; ssh_apply || die 'SSH did not restart.'
  for p in $p; do wait_listen "$p" || die "SSH is not listening on port $p."; done
  note "Host key: $(ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null | awk '{print $2}')"
  since=$EPOCHREALTIME; verify_login "$port" "$user" "$since" "Check 1$( ((moved)) && echo ' of 2'): log in on port $port."
  if ((moved)); then
    ssh_write "$port" "$body"; ssh_check "$port" "$body" || die 'Could not close the old SSH port.'; ssh_apply || die 'SSH did not restart.'
    wait_listen "$port" || die "SSH is not listening on port $port."
    for p in $old; do if [[ $p != "$port" ]]; then if listen "$p"; then die "Port $p is still listening."; fi; if ufw_active; then ufw_drop_ssh "$p"; fi; fi; done
    since=$EPOCHREALTIME; verify_login "$port" "$user" "$since" "Check 2 of 2: the old port is closed. Log in once more on port $port."
  fi
  # Commit and rollback exclude each other, even if the timer fires right now.
  exec 8>"$TX/lock"; flock 8
  if [[ -e $TX/rollback-started ]] || ! touch "$TX/committed"; then exec 8>&-; die 'The rollback already started.'; fi
  exec 8>&-; ROLLBACK_ARMED=0; systemctl stop "$UNIT.timer" 2>> "$LOG" || true; ok 'SSH change committed.'
  if [[ -f $F2B_JAIL ]] && is_active fail2ban; then change_begin "Fail2Ban SSH port $port"; change_reloads fail2ban; sed "s/^port = .*/port = $port/" "$F2B_JAIL" > "$TMPD/jail"; if cmp -s "$TMPD/jail" "$F2B_JAIL"; then rm -rf "$CHANGE"; CHANGE=''; else write_file "$F2B_JAIL" 644 < "$TMPD/jail"; run 'Update Fail2Ban port' systemctl restart fail2ban; fi; fi
}
ssh_require_login(){ # USER : must be able to get in with a key and become root
  id "$1" >/dev/null 2>&1 || die "No such user: $1"; [[ $(key_count "$1") -gt 0 ]] || die "$1 has no SSH key. Add one first: guru ssh add-key $1"
  if [[ $1 != root ]]; then is_sudoer "$1" || die "$1 is not a sudo user; you could log in but not administer the server."; authorized_file "$1"
    [[ $(stat -c %A "$(user_home "$1")") != ?????w???? && $(stat -c %A "$(user_home "$1")") != ????????w? ]] || die "The home directory of $1 is writable by others, so SSH will ignore its keys. Fix: chmod go-w $(user_home "$1")"; fi
}
ssh_pick_user(){ # first usable admin, preferring the person running this
  local u; if [[ -n ${SUDO_USER:-} && $(key_count "$SUDO_USER") -gt 0 ]]; then OUT=$SUDO_USER; return 0; fi
  OUT=''; while read -r u; do if [[ $(key_count "$u") -gt 0 ]] && is_sudoer "$u" && { [[ $u != root ]] || [[ $SSH_ROOT != no ]]; } && { [[ -z $SSH_ALLOW ]] || [[ " $SSH_ALLOW " == *" $u "* ]]; }; then OUT=$u; [[ $u == root ]] || return 0; fi; done < <(login_users)
}
ssh_client_config(){ # ALIAS HOST USER PORT
  printf 'Host %s\n    HostName %s\n    User %s\n    Port %s\n    IdentityFile ~/.ssh/%s_ed25519\n    IdentitiesOnly yes\n    AddKeysToAgent yes\n    # macOS only; ignored elsewhere\n    IgnoreUnknown UseKeychain\n    UseKeychain yes\n    ServerAliveInterval 60\n    ServerAliveCountMax 3\n    ForwardAgent no\n' "$1" "$2" "$3" "$4" "$1"
}
cmd_ssh(){
  local sub=${1:-status} user port body root=no users u n line f; shift || true
  case $sub in
    status) ssh_load; heading 'SSH server'; kv 'Port' "$SSH_PORTS"; kv 'Root login' "$SSH_ROOT"; kv 'Password login' "$SSH_PASS"; kv 'Allowed users' "${SSH_ALLOW:-everyone with a login}"; kv 'Max auth tries' "$(ssh_get maxauthtries)"
      if [[ -f $SSHD_OURS ]]; then kv 'Managed by' 'Server Guru'; elif [[ -f $SSHD_V1 ]]; then kv 'Managed by' 'vps-bootstrap 1.0.0 (adopted on next change)'; fi
      heading 'Sessions'; n=$(who); sed 's/^/  /' <<< "${n:-Nobody is logged in}" ;;
    harden)
      user=''; users=''; while (($#)); do case $1 in --user) user=${2:-}; shift 2;; --allow) users=${2:-}; shift 2;; --keep-root-key) root=prohibit-password; shift;; *) usage_die 'Usage: guru ssh harden [--user ADMIN] [--allow "user1 user2"] [--keep-root-key]';; esac; done
      ssh_load; if [[ -z $user ]]; then ssh_pick_user; user=$OUT; fi
      need user "$user" 'Admin user who will verify the login'; if [[ $user == root ]]; then [[ $root != no ]] || die 'Hardening turns root login off. Create an admin first: guru user add NAME --sudo'; fi
      ssh_require_login "$user"; users=${users:-$SSH_ALLOW}
      if [[ -z $users ]]; then while read -r u; do if [[ $u != root && $(key_count "$u") -gt 0 ]]; then users+=" $u"; fi; done < <(login_users); fi
      [[ " $users " == *" $user "* ]] || users+=" $user"; if [[ $root != no && " $users " != *' root '* ]]; then users+=' root'; fi; users=$(xargs <<< "$users")
      for u in $users; do [[ $u =~ ^[a-zA-Z0-9_.@*?-]+$ ]] || die "Invalid user: $u"; done
      note "Password login off, root login '$root', allowed: $users"; confirm 'Apply this SSH policy?' || die 'Cancelled.'
      need_lock; ssh_tx "${SSH_PORTS%% *}" "$(ssh_hardened_body "$root" "$users")" "$user" ;;
    port)
      need port "${1:-}" 'New SSH port' 48222; valid_port "$port" || die 'Invalid port.'; port=$((10#$port)); ((port==22 || port>=1024)) || die 'Use 22 or a port from 1024 to 65535.'
      ssh_load; [[ $SSH_PORTS != "$port" ]] || die "SSH already uses port $port."; ssh_pick_user; user=$OUT
      if [[ -z $user ]]; then need user '' 'User who will verify the login'; id "$user" >/dev/null 2>&1 || die 'No such user.'; fi
      body=$(ssh_managed | grep -viE '^(#|port[[:space:]])' || true); need_lock; ssh_tx "$port" "$body" "$user" ;;
    allow|disallow)
      need user "${1:-}" 'Username'; ssh_load; body=$(ssh_managed | grep -viE '^(#|port[[:space:]])' || true); grep -q '^AllowUsers ' <<< "$body" || die 'No SSH user list is in force. Create one with: guru ssh harden'
      if [[ $sub == allow ]]; then id "$user" >/dev/null 2>&1 || die "No such user: $user"; [[ " $SSH_ALLOW " != *" $user "* ]] || die "$user is already allowed."; users="$SSH_ALLOW $user"
      else [[ " $SSH_ALLOW " == *" $user "* ]] || die "$user is not in the list."; [[ $user != "${SUDO_USER:-}" ]] || die 'Refusing to remove the account you are using.'; users=''; for u in $SSH_ALLOW; do [[ $u == "$user" ]] || users+=" $u"; done; users=$(xargs <<< "$users"); [[ -n $users ]] || die 'That would leave nobody able to log in.'; fi
      SSH_ALLOW=$users; ssh_pick_user; [[ -n $OUT && " $users " == *" $OUT "* ]] || die 'No administrator with an SSH key would remain.'; u=$OUT
      need_lock; ssh_tx "${SSH_PORTS%% *}" "$(sed "s/^AllowUsers .*/AllowUsers $users/" <<< "$body")" "$u" ;;
    keys)
      for u in ${1:-$(login_users | xargs)}; do id "$u" >/dev/null 2>&1 || die "No such user: $u"; f=$(user_home "$u")/.ssh/authorized_keys; [[ -s $f ]] || continue; heading "$u"; n=0
        while IFS= read -r line; do [[ $line =~ ^[[:space:]]*(#|$) ]] && continue; n=$((n+1)); printf '  %2d  %s\n' "$n" "$(ssh-keygen -lf /dev/stdin <<< "$line" 2>/dev/null || echo 'unreadable key')"; done < "$f"; done; if [[ -z ${n:-} ]]; then say '  No SSH keys found. Add one with: guru ssh add-key USER'; fi ;;
    add-key) need user "${1:-}" 'Username'; id "$user" >/dev/null 2>&1 || die "No such user: $user"; (($#<2)) || shift; line=''; if (($#)) && [[ $1 != "$user" ]]; then line="$*"; fi; need line "$line" 'Public key (one line)'; need_lock; change_begin "SSH key added for $user"; key_add "$user" "$line" ;;
    remove-key)
      need user "${1:-}" 'Username'; id "$user" >/dev/null 2>&1 || die "No such user: $user"; if [[ -z ${2:-} ]]; then "$BASH" "$SELF" ssh keys "$user"; fi; need n "${2:-}" 'Key number'; [[ $n =~ ^[1-9][0-9]*$ ]] || die 'Invalid key number.'
      authorized_file "$user"; ((n<=$(key_count "$user"))) || die 'No such key.'; ssh_load
      if [[ $(key_count "$user") == 1 && $SSH_PASS == no ]]; then confirm_typed "This is the last key for $user and password login is off." "$user" || die 'Cancelled.'; else confirm "Remove key $n of $user?" || die 'Cancelled.'; fi
      need_lock; change_begin "SSH key removed for $user"; if ((DRY)); then return 0; fi; backup_file "$KEYFILE"; awk -v n="$n" '!/^[ \t]*(#|$)/{i++; if(i==n) next} {print}' "$KEYFILE" > "$TMPD/keys"; cat "$TMPD/keys" > "$KEYFILE"; ok 'Key removed. Existing sessions stay open.' ;;
    client-config) ssh_load; ssh_pick_user; ssh_client_config "${1:-$(hostname -s)}" "${2:-$(local_ip)}" "${OUT:-USER}" "${SSH_PORTS%% *}" ;;
    sessions) who -u; heading 'Recent logins'; (last -n 15 2>/dev/null || journalctl -q -t sshd -t sshd-session -o short --no-pager | grep Accepted | tail -15) || true ;;
    *) usage_die 'Usage: guru ssh status | harden [--user ADMIN] [--allow "u1 u2"] [--keep-root-key] | port N | allow|disallow USER | keys [USER] | add-key USER KEY | remove-key USER N | sessions | client-config [ALIAS] [HOST]' ;;
  esac
}

# ────────────────────── 8. Firewall and Fail2Ban ──────────────────────

F2B_JAIL=/etc/fail2ban/jail.d/sshd.local
public_listeners(){ # proto port process : sockets reachable from outside
  ss -H -lntup 2>/dev/null | awk '{a=$5; n=match(a,/:[0-9]+$/); h=substr(a,1,n-1); p=substr(a,n+1); if (h ~ /^127\./ || h=="[::1]" || h ~ /%lo$/ || h ~ /^\[::ffff:127\./) next; q="-"; if (match($0,/\(\("[^"]+"/)) q=substr($0,RSTART+3,RLENGTH-4); k=$1" "p; if(!(k in s)){s[k]=1; print $1,p,q}}' | sort -k2n
}
fw_ensure_ssh(){ local p; ssh_load; for p in $SSH_PORTS; do run "Allow SSH on $p" ufw allow "$p/tcp" comment SSH; done; }
fw_offer_listeners(){ # never silently cut off something that is already public
  local proto port proc
  while read -r -u 7 proto port proc; do
    [[ " $SSH_PORTS " == *" $port "* || $port == 80 || $port == 443 || $port == 68 || $port == 546 || $port == 5353 ]] && continue
    case $port in 3306|5432|6379|27017|9200|11211|2375) warn "$proc listens publicly on $port. Databases and APIs like this should not be exposed.";; esac
    if confirm "Keep $proc reachable on $port/$proto?"; then run "Allow $port/$proto" ufw allow "$port/$proto" comment "$proc"; fi
  done 7< <(public_listeners)
}
cmd_firewall(){
  local sub=${1:-status} spec from='' comment='' n rule p args=(); shift || true
  if [[ $sub != status ]]; then need_lock; ensure_pkg ufw; fi
  case $sub in
    status) if have ufw; then ufw status verbose; heading 'Numbered rules'; ufw status numbered | sed '1,/^--/d'; else warn 'UFW is not installed. Run: guru firewall enable'; fi; heading 'Listening publicly'; public_listeners | awk '{printf "  %-5s %-7s %s\n",$1,$2,$3}' ;;
    enable)
      ufw_active && { ok 'Firewall is already active.'; return 0; }; fw_ensure_ssh; fw_offer_listeners
      if listen 80 || listen 443; then run 'Allow HTTP' ufw allow 80/tcp comment HTTP; run 'Allow HTTPS' ufw allow 443/tcp comment HTTPS; fi
      confirm 'Block all other incoming traffic now?' || die 'Cancelled.'; run 'Deny incoming by default' ufw default deny incoming; run 'Allow outgoing' ufw default allow outgoing; run 'Enable firewall' ufw --force enable ;;
    disable) confirm_typed 'This opens every listening port to the internet.' DISABLE || die 'Cancelled.'; run 'Disable firewall' ufw disable ;;
    allow|deny|limit)
      need spec "${1:-}" 'Port (for example 8080, 8080/tcp, 6000:6100/udp)'; shift || true; while (($#)); do case $1 in --from) from=${2:-}; valid_ip "$from" || die 'Invalid address.'; shift 2;; --comment) comment=${2:-}; shift 2;; *) usage_die "Unknown option: $1";; esac; done
      [[ $spec =~ ^([0-9]{1,5})(:([0-9]{1,5}))?(/(tcp|udp))?$ ]] || die 'Use PORT, PORT/tcp, PORT/udp or FROM:TO/proto.'; p=${BASH_REMATCH[5]}; n=${BASH_REMATCH[1]}${BASH_REMATCH[2]}; valid_port "${BASH_REMATCH[1]}" || die 'Invalid port.'; [[ $n != *:* || -n $p ]] || die 'A port range needs /tcp or /udp.'
      if [[ $sub == deny && -z $from ]]; then ssh_load; [[ " $SSH_PORTS " != *" ${n%%:*} "* ]] || die 'That would block SSH.'; fi
      if [[ -n $from ]]; then args=("$sub" from "$from" to any port "$n"); if [[ -n $p ]]; then args+=(proto "$p"); fi; else args=("$sub" "$spec"); fi
      if [[ -n $comment ]]; then [[ $comment != *\'* ]] || die "Comments cannot contain a single quote."; args+=(comment "$comment"); fi; run "${sub^} $spec${from:+ from $from}" ufw "${args[@]}"
      if ((!DRY)) && ! ufw_active; then warn 'The firewall is not active yet. Run: guru firewall enable'; fi ;;
    delete)
      if [[ -z ${1:-} ]]; then ufw status numbered; fi; need n "${1:-}" 'Rule number'; [[ $n =~ ^[1-9][0-9]*$ ]] || die 'Invalid rule number.'
      rule=$(ufw status numbered | sed -nE "s/^\[ *$n\] +//p"); [[ -n $rule ]] || die 'No such rule.'; ssh_load
      for p in $SSH_PORTS; do if [[ $rule =~ ^$p(/tcp)?[[:space:]] || ( $p == 22 && $rule == OpenSSH* ) ]]; then confirm_typed "Rule $n lets SSH in: $rule" "$p" || die 'Cancelled.'; fi; done
      confirm "Delete rule: $(xargs -0 <<< "$rule" | head -1)?" || die 'Cancelled.'; run "Delete rule $n" ufw --force delete "$n" ;;
    *) usage_die 'Usage: guru firewall status | enable | disable | allow|deny|limit PORT[/proto] [--from IP] [--comment TEXT] | delete N' ;;
  esac
}
f2b_apply(){ if run 'Check Fail2Ban configuration' fail2ban-client -t && run 'Enable Fail2Ban' systemctl enable fail2ban && run 'Start Fail2Ban' systemctl restart fail2ban && run 'Check SSH jail' f2b_wait; then return 0; fi; if ((!DRY)); then change_abort; systemctl restart fail2ban >> "$LOG" 2>&1 || true; fi; die 'Fail2Ban rejected the configuration; previous file restored.'; }
f2b_wait(){ local i; for i in {1..20}; do if fail2ban-client status sshd; then return 0; fi; sleep .5; done; return 1; }
f2b_jail(){ # PORTS MAXRETRY FINDTIME BANTIME IGNORE
  local action=ufw; if ! ufw_active; then action=iptables-multiport; fi
  write_file "$F2B_JAIL" 644 <<CONF
[sshd]
enabled = true
port = ${1// /,}
backend = systemd
banaction = $action
maxretry = $2
findtime = $3
bantime = $4
bantime.increment = true
bantime.factor = 2
bantime.maxtime = 1w
ignoreip = $5
CONF
}
f2b_get(){ local v=''; if [[ -f $F2B_JAIL ]]; then v=$(sed -n "s/^$1 = //p" "$F2B_JAIL" | head -1); fi; printf '%s' "${v:-$2}"; }
f2b_install(){ ensure_pkg fail2ban python3-systemd; if ((!DRY)); then ssh_load; fi; change_begin 'Fail2Ban SSH jail'; change_reloads fail2ban; f2b_jail "$SSH_PORTS" "$(f2b_get maxretry 5)" "$(f2b_get findtime 10m)" "$(f2b_get bantime 1h)" "$(f2b_get ignoreip '127.0.0.1/8 ::1')"; f2b_apply; }
cmd_fail2ban(){
  local sub=${1:-status} ip m f b ig
  case $sub in
    status) have fail2ban-client || die 'Fail2Ban is not installed. Run: guru fail2ban install'; fail2ban-client status; fail2ban-client status sshd ;;
    install) need_lock; ssh_load; f2b_install ;;
    ban|unban|trust)
      have fail2ban-client || die 'Fail2Ban is not installed.'; need ip "${2:-}" 'IP address'; [[ $sub == unban && $ip == all ]] || valid_ip "$ip" || die 'Invalid IP address.'; need_lock
      case $sub in
        ban) [[ $ip != "$(who -m 2>/dev/null | sed -n 's/.*(\(.*\))/\1/p')" ]] || die 'That is your own address.'; run "Ban $ip" fail2ban-client set sshd banip "$ip" ;;
        unban) if [[ $ip == all ]]; then run 'Unban all' fail2ban-client unban --all; else run "Unban $ip" fail2ban-client unban "$ip"; fi ;;
        trust) [[ -f $F2B_JAIL ]] || die 'Run first: guru fail2ban install'; change_begin "Fail2Ban trusts $ip"; change_reloads fail2ban; ssh_load; ig=$(f2b_get ignoreip '127.0.0.1/8 ::1'); [[ " $ig " != *" $ip "* ]] || die 'Already trusted.'; f2b_jail "$SSH_PORTS" "$(f2b_get maxretry 5)" "$(f2b_get findtime 10m)" "$(f2b_get bantime 1h)" "$ig $ip"; f2b_apply ;;
      esac ;;
    tune) [[ -f $F2B_JAIL ]] || die 'Run first: guru fail2ban install'; need m "${2:-}" 'Failures before a ban' "$(f2b_get maxretry 5)"; need f "${3:-}" 'Counting window' "$(f2b_get findtime 10m)"; need b "${4:-}" 'First ban length' "$(f2b_get bantime 1h)"
      [[ $m =~ ^[1-9][0-9]{0,2}$ && $f =~ ^[1-9][0-9]*[smhdw]?$ && $b =~ ^[1-9][0-9]*[smhdw]?$ ]] || die 'Use a number, then times such as 10m or 1h.'; need_lock; ssh_load; change_begin 'Fail2Ban limits'; change_reloads fail2ban; f2b_jail "$SSH_PORTS" "$m" "$f" "$b" "$(f2b_get ignoreip '127.0.0.1/8 ::1')"; f2b_apply ;;
    *) usage_die 'Usage: guru fail2ban status | install | ban IP | unban IP|all | trust IP | tune [RETRIES WINDOW BANTIME]' ;;
  esac
}

# ───────────────────────────── 9. Docker ─────────────────────────────

need_docker(){ have docker || die 'Docker is not installed. Run: guru docker install'; docker info >/dev/null 2>&1 || die 'The Docker daemon is not responding. Check: guru service status docker'; }
docker_install(){ # official|ubuntu
  local src=$1 ID='' VERSION_CODENAME='' p; . /etc/os-release
  if have docker; then ok "Docker is already installed: $(docker --version)"; return 0; fi
  for p in containerd containerd.io runc podman-docker; do if pkg_installed "$p"; then die "Another container runtime is installed ($p); remove it first."; fi; done
  if [[ $src == official ]] && ! probe "https://download.docker.com/linux/$ID/gpg"; then
    warn 'The official Docker repository is unreachable from here.'; confirm 'Use the Ubuntu-packaged Docker instead?' || die 'Docker repository unavailable.'; src=ubuntu
  fi
  if [[ $src == official ]]; then
    change_begin 'Docker APT repository'
    if ((!DRY)); then curl -fsSL --connect-timeout 10 --max-time 60 "https://download.docker.com/linux/$ID/gpg" -o "$TMPD/docker.asc"; else : > "$TMPD/docker.asc"; fi
    write_file /etc/apt/keyrings/docker.asc 644 < "$TMPD/docker.asc"
    write_file /etc/apt/sources.list.d/docker.sources 644 <<CONF
Types: deb
URIs: https://download.docker.com/linux/$ID
Suites: $VERSION_CODENAME
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
CONF
    if ! apt_refresh; then change_abort; die 'Docker repository failed; newly added repository removed.'; fi
    run 'Install Docker (official)' apt_do install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  else ensure_pkg docker.io docker-compose-v2 docker-buildx; fi
  run 'Enable Docker' systemctl enable --now docker containerd
}
docker_config(){ # TITLE JQ_FILTER [jq args] : validated, restored on failure
  local title=$1 filter=$2; shift 2; ensure_pkg jq
  if [[ -s /etc/docker/daemon.json ]]; then cp /etc/docker/daemon.json "$TMPD/daemon.old"; else echo '{}' > "$TMPD/daemon.old"; fi
  jq "$@" "$filter" "$TMPD/daemon.old" > "$TMPD/daemon.new" || die 'The existing /etc/docker/daemon.json is not valid JSON.'
  if cmp -s <(jq -S . "$TMPD/daemon.old") <(jq -S . "$TMPD/daemon.new"); then ok "$title: already set."; return 0; fi
  run 'Validate Docker settings' dockerd --validate --config-file="$TMPD/daemon.new" || die 'Docker rejects these settings; nothing was changed.'
  change_begin "Docker: $title"; change_reloads docker; write_file /etc/docker/daemon.json 644 < "$TMPD/daemon.new"
  if ! run 'Restart Docker' reload_service docker; then change_abort; reload_service docker >> "$LOG" 2>&1 || true; die 'Docker settings rejected; previous configuration restored.'; fi
}
# shellcheck disable=SC2016
DF_DEFAULTS='. + {"log-driver":"local","log-opts":{"max-size":"20m","max-file":"5"},"live-restore":$live,"iptables":true,"ip6tables":true}'
DF_LOOPBACK='. + {"ip":"127.0.0.1"} | .["default-network-opts"].bridge["com.docker.network.bridge.host_binding_ipv4"]="127.0.0.1"'
# shellcheck disable=SC2016
DF_MIRROR='. + {"registry-mirrors":[$m]}'
docker_defaults(){
  local live=true; if [[ $(docker info -f '{{.Swarm.LocalNodeState}}' 2>/dev/null) == active ]]; then live=false; warn 'Swarm is active, so live-restore stays off.'; fi
  docker_config 'log limits and live restore' "$DF_DEFAULTS" --argjson live "$live"
}
docker_public(){ # containers publishing on every interface
  docker ps --format '{{.Names}}\t{{.Ports}}' 2>/dev/null | awk -F'\t' '{n=split($2,a,", "); o=""; for(i=1;i<=n;i++) if(a[i] ~ /^(0\.0\.0\.0|\[::\]):/) o=o (o?", ":"") a[i]; if(o) print $1"\t"o}'
}
docker_selftest(){ # sets PULL_OK BIND_OK
  local network verified=0 binding; PULL_OK=0; BIND_OK=0
  if run 'Test image pull and run' timeout 180 docker run --rm hello-world; then PULL_OK=1; else warn 'Docker is installed but the test container failed; see above. If the pull itself failed, set a mirror: guru docker mirror URL'; return 0; fi
  TEST_NAME=guru-test-$$; TEST_NET=guru-net-$$
  if run 'Pull Nginx test image' timeout 180 docker pull nginx:alpine && docker network create "$TEST_NET" >> "$LOG" 2>&1; then
    for network in bridge "$TEST_NET"; do
      if timeout 60 docker run -d --name "$TEST_NAME" --network "$network" -p 80 nginx:alpine >> "$LOG" 2>&1; then
        binding=$(docker port "$TEST_NAME" 80/tcp || true)
        if [[ ! $binding =~ ^127\.0\.0\.1:[0-9]+$ ]]; then warn "Port mapping on $network is not loopback-only: $binding"
        elif curl -fsSI --retry 8 --retry-all-errors --retry-delay 1 --max-time 5 "http://$binding" >> "$LOG" 2>&1; then verified=$((verified+1)); else warn "Test container did not answer on $binding"; fi
      fi
      docker rm -f "$TEST_NAME" >> "$LOG" 2>&1 || true
    done
    docker network rm "$TEST_NET" >> "$LOG" 2>&1 || true
  fi
  TEST_NAME=''; TEST_NET=''; if ((verified==2)); then BIND_OK=1; ok 'Published ports default to 127.0.0.1.'; fi
}
cmd_docker(){
  local sub=${1:-status} v url code; shift || true
  case $sub in
    install) v=${1:-official}; [[ $v == official || $v == ubuntu ]] || usage_die 'Usage: guru docker install [official|ubuntu]'; need_supported; need_lock; docker_install "$v"; if ((!DRY)); then docker_defaults; fi ;;
    status) need_docker; kv Docker "$(docker version -f '{{.Server.Version}}')"; docker info -f 'Containers={{.ContainersRunning}}/{{.Containers}} Logging={{.LoggingDriver}} LiveRestore={{.LiveRestoreEnabled}} Mirrors={{json .RegistryConfig.Mirrors}}' | sed 's/^/  /'; docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}\t{{.Ports}}'; heading 'Disk use'; docker system df ;;
    logs|start|stop|restart|inspect) need_docker; need v "${1:-}" 'Container name'; docker inspect -f ok -- "$v" >/dev/null 2>&1 || die "No such container: $v"
      case $sub in logs) docker logs --tail "${2:-100}" -- "$v" ;; inspect) docker inspect -- "$v" ;; *) if [[ $sub == stop ]]; then confirm "Stop $v?" || die 'Cancelled.'; fi; run "${sub^} $v" docker "$sub" -- "$v";; esac ;;
    stacks) need_docker; docker compose ls -a ;;
    update) need_docker; need v "${1:-}" 'Compose project directory'; [[ -d $v ]] || die 'No such directory.'; (cd "$v" && docker compose config -q) || die 'No valid Compose file there.'; confirm "Pull new images and recreate $v?" || die 'Cancelled.'
      run 'Pull images' docker compose --project-directory "$v" pull; run 'Recreate changed containers' docker compose --project-directory "$v" up -d; docker compose --project-directory "$v" ps ;;
    prune) need_docker; docker system df; if [[ ${1:-} == --all ]]; then confirm_typed 'This deletes stopped containers and every image no container uses. Volumes are kept.' PRUNE || die 'Cancelled.'; run 'Prune Docker' docker system prune -af; else confirm 'Delete dangling images, stopped containers and unused networks? Volumes are kept.' || die 'Cancelled.'; run 'Prune Docker' docker system prune -f; fi; docker system df ;;
    mirror) need_docker; need url "${1:-}" 'Registry mirror (or: off)' https://docker.arvancloud.ir; need_lock
      if [[ $url == off ]]; then docker_config 'registry mirror off' 'del(.["registry-mirrors"])'; return 0; fi
      url=${url%/}; [[ $url =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?$ ]] || die 'Expected an HTTPS registry origin.'; code=$(http_code "$url/v2/"); [[ $code == 200 || $code == 401 ]] || warn "Mirror probe returned ${code:-nothing}."
      docker_config "registry mirror $url" "$DF_MIRROR" --arg m "$url" ;;
    defaults) need_docker; need_lock; docker_defaults ;;
    loopback) need_docker; need_lock; v=$(docker_public)
      if [[ -n $v ]]; then warn 'These running containers publish on all interfaces. Ones without an explicit 0.0.0.0 become local-only at their next restart:'; sed 's/^/    /' <<< "$v"; fi
      confirm 'Make 127.0.0.1 the default for published ports?' || die 'Cancelled.'; docker_config 'loopback-only published ports' "$DF_LOOPBACK" ;;
    exposed) need_docker; v=$(docker_public); if [[ -z $v ]]; then ok 'No container is published on public interfaces.'; else warn 'Published publicly. Docker bypasses UFW for these:'; sed 's/^/    /' <<< "$v"; note 'Bind to 127.0.0.1 instead (for example -p 127.0.0.1:8080:80) and use Nginx in front.'; fi ;;
    test) need_docker; docker_selftest; ((PULL_OK && BIND_OK)) || die 'Docker self-test found problems.' ;;
    *) usage_die 'Usage: guru docker install [official|ubuntu] | status | logs|start|stop|restart|inspect NAME | stacks | update DIR | prune [--all] | mirror URL|off | defaults | loopback | exposed | test' ;;
  esac
}

# ───────────────────────── 10. Nginx and TLS ─────────────────────────

NGX=/etc/nginx
nginx_commit(){ # validate what was written, or put everything back
  ((DRY)) && return 0
  if ! nginx -t >> "$LOG" 2>&1; then nginx -t 2>&1 | sed 's/^/    /' >&2 || true; change_abort; die 'Nginx rejected the configuration; previous files restored.'; fi
  if is_active nginx; then run 'Reload Nginx' systemctl reload nginx; else run 'Start Nginx' systemctl enable --now nginx; fi
}
listen6(){ if [[ -s /proc/net/if_inet6 ]]; then printf '    listen [::]:80;\n'; fi; }
nginx_install(){
  ensure_pkg nginx certbot python3-certbot-nginx; change_begin 'Nginx defaults'; change_reloads nginx
  # A second http-level server_tokens is an error, so edit an active one in place.
  if [[ -f $NGX/nginx.conf ]] && grep -Eq '^[[:space:]]*server_tokens[[:space:]]' "$NGX/nginx.conf"; then sed -E 's/^([[:space:]]*)server_tokens[[:space:]].*/\1server_tokens off;/' "$NGX/nginx.conf" > "$TMPD/nginx.conf"; write_file "$NGX/nginx.conf" 644 < "$TMPD/nginx.conf"
  elif [[ ! -f $NGX/conf.d/00-vps-bootstrap.conf ]]; then write_file "$NGX/conf.d/00-server-guru.conf" 644 <<< 'server_tokens off;'; fi
  mut install -d -m 755 /var/www/maintenance; nginx_commit; run 'Enable Nginx' systemctl enable --now nginx; run 'Enable certificate renewal' systemctl enable --now certbot.timer
}
site_file(){ valid_domain "$1" || die 'Invalid domain.'; SITE=$NGX/sites-available/$1; [[ -e $SITE ]] || die "No such site: $1 (see: guru nginx sites)"; }
nginx_add(){
  local domain=${1:-} mode='' target='' names body; shift || true; need domain "$domain" 'Domain'; domain=${domain,,}; valid_domain "$domain" || die 'Invalid domain.'; names=$domain
  while (($#)); do case $1 in --proxy|--static|--redirect) mode=${1#--}; target=${2:-}; shift 2 || usage_die "$1 needs a value";; --www) names="$domain www.$domain"; shift;; *) usage_die "Unknown option: $1";; esac; done
  if [[ -z $mode ]]; then ask 'Type: proxy, static or redirect' proxy; mode=$REPLY; fi
  case $mode in
    proxy) need target "$target" 'Local port or URL to forward to' 3000; if [[ $target =~ ^[0-9]+$ ]]; then valid_port "$target" || die 'Invalid port.'; target=http://127.0.0.1:$target; fi; [[ $target =~ ^https?://[a-zA-Z0-9.-]+(:[0-9]{1,5})?(/[a-zA-Z0-9._/-]*)?$ ]] || die 'Invalid proxy target.'
      body="    client_max_body_size 50m;
    location / {
        proxy_pass $target;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$guru_connection_upgrade;
        proxy_read_timeout 300s;
    }" ;;
    static) need target "$target" 'Directory' "/var/www/$domain"; [[ $target =~ ^/[a-zA-Z0-9._/-]+$ && $target != *..* ]] || die 'Use an absolute path without spaces.'
      body="    root $target;
    index index.html;
    location / { try_files \$uri \$uri/ =404; }
    location ~ /\\.(?!well-known/) { deny all; }" ;;
    redirect) need target "$target" 'Destination URL'; [[ $target =~ ^https?://[a-zA-Z0-9.-]+(:[0-9]{1,5})?(/[a-zA-Z0-9._/-]*)?$ ]] || die 'Invalid redirect URL.'; body="    location / { return 301 ${target%/}\$request_uri; }" ;;
    *) die 'Type must be proxy, static or redirect.' ;;
  esac
  have nginx || die 'Nginx is not installed. Run: guru nginx install'; [[ ! -e $NGX/sites-available/$domain ]] || die "Site $domain already exists."; need_lock
  if grep -RqsE "server_name[^;]*[[:space:]]${domain//./\\.}[[:space:];]" "$NGX/sites-enabled/" "$NGX/conf.d/"; then die "$domain is already served by another enabled site."; fi
  change_begin "Nginx site $domain"; change_reloads nginx
  # shellcheck disable=SC2016
  if [[ $mode == proxy && ! -f $NGX/conf.d/01-server-guru-map.conf ]]; then write_file "$NGX/conf.d/01-server-guru-map.conf" 644 <<< 'map $http_upgrade $guru_connection_upgrade { default upgrade; "" close; }'; fi
  if [[ $mode == static && ! -d $target ]]; then mut install -d -m 755 "$target"; if ((!DRY)); then printf '<!doctype html><title>%s</title><p>%s is ready.</p>\n' "$domain" "$domain" > "$target/index.html"; chmod 644 "$target/index.html"; fi; fi
  { printf '# Managed by Server Guru: %s %s\nserver {\n    listen 80;\n' "$mode" "$target"; listen6; printf '    server_name %s;\n    add_header X-Content-Type-Options nosniff always;\n    add_header X-Frame-Options SAMEORIGIN always;\n    add_header Referrer-Policy strict-origin-when-cross-origin always;\n%s\n}\n' "$names" "$body"; } > "$TMPD/site"
  write_file "$NGX/sites-available/$domain" 644 < "$TMPD/site"; backup_file "$NGX/sites-enabled/$domain"; mut ln -s "$NGX/sites-available/$domain" "$NGX/sites-enabled/$domain"; nginx_commit
  if ((!DRY)) && [[ $mode == static ]] && ! runuser -u www-data -- test -r "$target"; then warn "Nginx (www-data) cannot read $target; visitors will get 403."; fi
  ok "http://$domain is configured. For HTTPS, point DNS here and run: guru ssl issue $domain$([[ $names == *www* ]] && echo ' --www')"
}
cmd_nginx(){
  local sub=${1:-status} f d state what tls; shift || true
  if [[ $sub != install && $sub != add ]]; then have nginx || die 'Nginx is not installed. Run: guru nginx install'; fi
  case $sub in
    install) need_supported; need_lock; nginx_install ;;
    status) nginx -v 2>&1 | sed 's/^/  /'; kv Service "$(systemctl is-active nginx || true)"; if nginx -t 2>/dev/null; then ok 'Configuration is valid.'; else nginx -t || true; fi; "$BASH" "$SELF" nginx sites ;;
    sites) for f in "$NGX"/sites-available/*; do [[ -f $f ]] || continue; d=${f##*/}; if [[ -e $NGX/sites-enabled/$d ]]; then state="$G$S_OK$N"; else state="$D$S_OFF$N"; fi; what=$(sed -n 's/^# Managed by Server Guru: //p' "$f" | head -1); if grep -q 'ssl_certificate ' "$f"; then tls=https; else tls=http; fi; pad "$d" 36; printf '  %s %s %-6s %s\n' "$state" "$OUT" "$tls" "${what:-custom}"; done ;;
    add) nginx_add "$@" ;;
    enable) need d "${1:-}" 'Site'; if [[ $d == default ]]; then SITE=$NGX/sites-available/default; else site_file "$d"; fi; [[ ! -e $NGX/sites-enabled/$d ]] || die 'Already enabled.'; need_lock; change_begin "enable site $d"; change_reloads nginx; backup_file "$NGX/sites-enabled/$d"; mut ln -s "$SITE" "$NGX/sites-enabled/$d"; nginx_commit ;;
    disable|remove) need d "${1:-}" 'Site'; if [[ $d != default ]]; then site_file "$d"; fi; [[ $sub == disable || $d != default ]] || die 'Disable the default site instead.'; [[ $sub == remove || -L $NGX/sites-enabled/$d ]] || die 'Not enabled.'; confirm "${sub^} site $d?" || die 'Cancelled.'; need_lock; change_begin "$sub site $d"; change_reloads nginx
      if [[ -L $NGX/sites-enabled/$d ]]; then remove_file "$NGX/sites-enabled/$d"; fi; if [[ $sub == remove ]]; then remove_file "$SITE"; note 'Web files and certificates were kept. This can be reverted with: guru undo'; fi; nginx_commit ;;
    test) nginx -t ;;
    reload) nginx -t && run 'Reload Nginx' systemctl reload nginx ;;
    logs) f=/var/log/nginx/access.log; if [[ ${1:-} == error ]]; then f=/var/log/nginx/error.log; shift; fi; tail -n "${1:-50}" "$f" ;;
    top) awk '{ip[$1]++; st[$9]++} END{for(i in ip) print "ip",ip[i],i; for(s in st) print "status",st[s],s}' /var/log/nginx/access.log | sort -k1,1 -k2,2rn | awk '$1!=p{c=0; p=$1; print (p=="ip"?"  Requests by address":"  Responses by status")} c++<10{printf "    %8d  %s\n",$2,$3}' ;;
    *) usage_die 'Usage: guru nginx install | status | sites | add DOMAIN [--proxy PORT|URL | --static DIR | --redirect URL] [--www] | enable|disable|remove DOMAIN | test | reload | logs [error] [N] | top' ;;
  esac
}
cmd_ssl(){
  local sub=${1:-list} d email='' args=() name days c here there; shift || true
  if [[ $sub != list ]]; then have certbot || die 'Certbot is not installed. Run: guru nginx install'; fi
  case $sub in
    list) d=$(cert_rows); if [[ -z $d ]]; then say '  No certificates yet. Issue one with: guru ssl issue DOMAIN'; return 0; fi; while IFS=$'\t' read -r name days; do c="$G$S_OK$N"; if ((days<7)); then c="$R$S_BAD$N"; elif ((days<21)); then c="$Y$S_WARN$N"; fi; pad "$name" 40; printf '  %s %s %s days left\n' "$c" "$OUT" "$days"; done <<< "$d" ;;
    issue)
      need d "${1:-}" 'Domain'; shift || true; valid_domain "$d" || die 'Invalid domain.'; args=(-d "$d")
      while (($#)); do case $1 in --www) args+=(-d "www.$d"); shift;; --email) email=${2:-}; shift 2;; --staging) args+=(--staging); shift;; *) usage_die "Unknown option: $1";; esac; done
      if ! grep -RqsE "server_name[^;]*[[:space:]]${d//./\\.}[[:space:];]" "$NGX/sites-enabled/"; then die "No enabled Nginx site serves $d. Add one first: guru nginx add $d"; fi
      here=$(local_ip); there=$(getent ahostsv4 "$d" | awk '{print $1; exit}' || true)
      if [[ -z $there ]]; then die "$d does not resolve yet. Create its DNS record first."; elif [[ $there != "$here" ]]; then warn "$d points to $there; this server's own address is $here. That is fine behind NAT or a proxy, wrong otherwise."; confirm 'Continue?' || die 'Cancelled.'; fi
      if [[ -n $email ]]; then [[ $email =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]] || die 'Invalid email.'; args+=(--email "$email"); else args+=(--register-unsafely-without-email); fi
      need_lock; change_begin "certificate for $d"; change_reloads nginx; for c in "$NGX"/sites-enabled/*; do backup_file "$(readlink -f "$c")"; done
      run "Issue certificate for $d" certbot --nginx --non-interactive --agree-tos --redirect "${args[@]}" || die 'Certificate was not issued; see the output above.'; "$BASH" "$SELF" ssl list ;;
    renew) need_lock; if [[ ${1:-} == --test ]]; then run 'Test renewal' certbot renew --dry-run; else run 'Renew due certificates' certbot renew; fi ;;
    delete) need d "${1:-}" 'Certificate name'; valid_domain "$d" || die 'Invalid name.'; if grep -Rqs "/live/$d/" "$NGX/sites-enabled/"; then die "An enabled Nginx site still uses this certificate. Remove the site first."; fi; confirm_typed "Delete the certificate $d?" "$d" || die 'Cancelled.'; need_lock; run "Delete certificate $d" certbot delete --non-interactive --cert-name "$d" ;;
    *) usage_die 'Usage: guru ssl list | issue DOMAIN [--www] [--email ADDRESS] [--staging] | renew [--test] | delete NAME' ;;
  esac
}

# ──────────────────────────── 11. Backups ────────────────────────────

BK=$VAR/backups; BK_PATHS=$ETC/backup.paths; BK_HOOKS=$ETC/backup.d
backup_paths(){ if [[ -s $BK_PATHS ]]; then grep -vE '^[[:space:]]*(#|$)' "$BK_PATHS"; else printf '%s\n' /etc /root /home /var/www /opt /usr/local /var/spool/cron; fi; }
backup_pick(){ local b=$1; if [[ -z $b || $b == latest ]]; then b=$(find "$BK" -maxdepth 1 -name '*.tar.gz' -printf '%f\n' 2>/dev/null | sort | tail -1 || true); fi; [[ $b =~ ^[a-zA-Z0-9_][a-zA-Z0-9._-]*\.tar\.gz$ && -f $BK/$b ]] || die 'No such backup. See: guru backup list'; ARCHIVE=$BK/$b; }
backup_create(){
  local p rel=() name rc=0 hook need_kb free remote keep old part meta; name=$(hostname -s)-$(date +%Y%m%d-%H%M%S).tar.gz; remote=$(conf_get BACKUP_REMOTE)
  while read -r p; do if [[ -e $p ]]; then rel+=("${p#/}"); fi; done < <(backup_paths); ((${#rel[@]})) || die 'Nothing to back up.'
  if ((DRY)); then note "[dry-run] back up: ${rel[*]/#//}"; return 0; fi
  install -d -m 700 "$BK" "$BK_HOOKS"; exec 7>"$BK/.lock"; flock -n 7 || die 'A backup is already running.'; part=$BK/.partial; meta=$TMPD/meta/server-guru-meta
  need_kb=$(cd / && { du -sck --exclude="${BK#/}" --exclude=node_modules --exclude=.cache -- "${rel[@]}" 2>/dev/null || true; } | awk 'END{print $1}'); free=$(df -Pk "$BK" | awk 'NR==2{print $4}')
  ((free>need_kb/2+262144)) || die "Not enough free space: $((need_kb/1024)) MB to pack, $((free/1024)) MB free."
  # Hooks put database dumps in $GURU_DUMP_DIR; they travel inside the archive.
  mkdir -p "$meta/dumps"; dpkg --get-selections > "$meta/packages.txt"; systemctl list-unit-files --state=enabled --no-pager --no-legend > "$meta/enabled-units.txt"; if have ufw; then ufw status verbose > "$meta/ufw.txt" 2>&1 || true; fi
  for hook in "$BK_HOOKS"/*.sh; do [[ -f $hook ]] || continue; run "Hook ${hook##*/}" env GURU_DUMP_DIR="$meta/dumps" bash "$hook" || die "Backup hook failed: ${hook##*/}"; done
  run "Create $name" backup_tar "$part" "${rel[@]}" || die 'Backup failed.'
  run 'Verify archive' gzip -t "$part" || die 'Backup archive is corrupt.'
  mv "$part" "$BK/$name"; (cd "$BK" && sha256sum "$name" > "$name.sha256"); hbytes "$(stat -c %s "$BK/$name")"; note "$BK/$name ($OUT)"
  if [[ -n $remote ]]; then if ! run "Upload to $remote" rclone copy --include "$name" --include "$name.sha256" "$BK" "$remote"; then rc=1; warn 'Upload failed; the local copy is safe.'; fi; fi
  keep=$(conf_get BACKUP_KEEP 7)
  while read -r old; do rm -f -- "${BK:?}/${old:?}" "${BK:?}/${old:?}.sha256"; note "Removed old backup $old"; done < <(find "$BK" -maxdepth 1 -name '*.tar.gz' -printf '%T@ %f\n' | sort -rn | awk -v k="$keep" 'NR>k{print $2}')
  exec 7>&-; return "$rc"
}
# tar exits 1 when a live file changed while being read; the archive is still usable.
backup_tar(){ local out=$1 rc=0; shift; tar --warning=no-file-changed --exclude="${BK#/}" --exclude='*/node_modules' --exclude='*/.cache' --one-file-system -czf "$out" -C "$TMPD/meta" server-guru-meta -C / "$@" || rc=$?; ((rc<=1)); }
cmd_backup(){
  local sub=${1:-list} v f dest only=(); shift || true
  case $sub in
    create|now) backup_create ;;
    list) for f in "$BK"/*.tar.gz; do [[ -f $f ]] || { say '  No backups yet. Make one with: guru backup create'; break; }; hbytes "$(stat -c %s "$f")"; printf '  %-48s %10s  %s\n' "${f##*/}" "$OUT" "$(date -r "$f" '+%F %H:%M')"; done; kv 'Next automatic' "$(systemctl show -p NextElapseUSecRealtime --value server-guru-backup.timer 2>/dev/null | grep . || echo off)"; kv 'Remote' "$(conf_get BACKUP_REMOTE none)" ;;
    paths) backup_paths | sed 's/^/  /' ;;
    add-path) need v "${1:-}" 'Absolute path'; [[ $v == /* && -e $v && $v != *$'\n'* ]] || die 'That path does not exist.'; v=$(readlink -f "$v"); case $v in /|/proc*|/sys*|/dev*|/run*) die 'That path cannot be backed up.';; esac; if backup_paths | grep -Fx -- "$v" >/dev/null; then die 'Already included.'; fi; { backup_paths; echo "$v"; } > "$TMPD/paths"; change_begin "backup path $v"; write_file "$BK_PATHS" 600 < "$TMPD/paths"; ok "Added $v" ;;
    remove-path) need v "${1:-}" 'Path'; backup_paths | grep -Fx -- "$v" >/dev/null || die 'Not in the list.'; backup_paths | { grep -Fxv -- "$v" || true; } > "$TMPD/paths"; [[ -s $TMPD/paths ]] || die 'At least one path is needed.'; change_begin "backup path removed $v"; write_file "$BK_PATHS" 600 < "$TMPD/paths"; ok "Removed $v" ;;
    verify) backup_pick "${1:-}"; cd "$BK"; run 'Checksum' sha256sum -c "${ARCHIVE##*/}.sha256"; run 'Archive structure' tar -tzf "$ARCHIVE" ;;
    contents) backup_pick "${1:-}"; tar -tzf "$ARCHIVE" ;;
    restore)
      f=''; dest=$VAR/restore/$(date +%Y%m%d-%H%M%S); while (($#)); do case $1 in --to) dest=${2:-}; [[ $dest == /* ]] || die 'Use an absolute destination.'; shift 2;; --in-place) dest=/; shift;; *) if [[ -z $f ]]; then f=$1; else only+=("${1#/}"); fi; shift;; esac; done
      backup_pick "$f"; (cd "$BK"; run 'Checksum' sha256sum -c "${ARCHIVE##*/}.sha256") || die 'Checksum mismatch; refusing to restore.'
      if [[ $dest == / ]]; then ((${#only[@]})) || die 'Name the paths to restore in place, for example: guru backup restore latest --in-place etc/nginx'; confirm_typed "This overwrites live files: ${only[*]}" RESTORE || die 'Cancelled.'; need_lock; note 'Saving the current state first.'; v=$ARCHIVE; if ((!DRY)); then ln "$v" "$TMPD/restore.tar.gz" 2>/dev/null || cp "$v" "$TMPD/restore.tar.gz"; v=$TMPD/restore.tar.gz; fi; backup_create; ARCHIVE=$v
      else mut install -d -m 700 "$dest"; fi
      run "Restore to $dest" tar --numeric-owner -xpzf "$ARCHIVE" -C "$dest" "${only[@]}"; if [[ $dest == / ]]; then note 'Restart the services that use these files.'; else note 'Nothing live was changed. Copy what you need from there.'; fi ;;
    schedule) need v "${1:-}" 'Daily time (HH:MM) or off' 03:30
      if [[ $v == off ]]; then run 'Disable automatic backups' systemctl disable --now server-guru-backup.timer; return 0; fi
      [[ $v =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die 'Use HH:MM.'; need_lock; self_install; change_begin "daily backup at $v"; change_reloads systemd
      write_file /etc/systemd/system/server-guru-backup.service 644 <<CONF
[Unit]
Description=Server Guru backup
Wants=network-online.target
After=network-online.target
[Service]
Type=oneshot
Nice=15
IOSchedulingClass=idle
ExecStart=$BIN --yes backup create
CONF
      write_file /etc/systemd/system/server-guru-backup.timer 644 <<CONF
[Unit]
Description=Daily Server Guru backup
[Timer]
OnCalendar=*-*-* $v:00
Persistent=true
[Install]
WantedBy=timers.target
CONF
      mut systemctl daemon-reload; run "Back up daily at $v" systemctl enable server-guru-backup.timer; run 'Arm the timer' systemctl restart server-guru-backup.timer ;;
    remote) need v "${1:-}" 'rclone destination (remote:path) or off'; if [[ $v == off ]]; then conf_set BACKUP_REMOTE ''; ok 'Remote upload off.'; return 0; fi; [[ $v =~ ^[a-zA-Z0-9_.-]+:[^[:cntrl:]]*$ ]] || die 'Use remote:path'; ensure_pkg rclone; v=${v%/}; rclone listremotes | grep -Fx "${v%%:*}:" >/dev/null || die "rclone has no remote named ${v%%:*}. Create it with: sudo rclone config"; run 'Reach remote' rclone mkdir "$v"; conf_set BACKUP_REMOTE "$v"; ok "Backups will also go to $v" ;;
    *) usage_die 'Usage: guru backup create | list | verify [FILE] | contents [FILE] | restore [FILE] [--to DIR | --in-place PATH...] | schedule HH:MM|off | paths | add-path P | remove-path P | remote NAME:PATH|off' ;;
  esac
}

# ──────────────────── 12. Metrics, history, alerts ────────────────────

read_cpu(){ # sets CPU_PCT from the delta since the previous call
  local _ u n s i w q sq st t idle; read -r _ u n s i w q sq st _ < /proc/stat; idle=$((i+w)); t=$((u+n+s+idle+q+sq+st))
  CPU_DT=$((t-${CPU_T:-0})); CPU_PCT=0; if ((CPU_DT>0)); then CPU_PCT=$((100*(CPU_DT-(idle-${CPU_I:-0}))/CPU_DT)); fi; if ((CPU_PCT<0)); then CPU_PCT=0; fi; CPU_T=$t; CPU_I=$idle
}
read_mem(){ # KB
  local k v _ free=0 buf=0 cached=0 avail='' sfree=0; MEM_TOTAL=1; SWAP_TOTAL=0
  while read -r k v _; do case $k in MemTotal:) MEM_TOTAL=$v;; MemAvailable:) avail=$v;; MemFree:) free=$v;; Buffers:) buf=$v;; Cached:) cached=$v;; SwapTotal:) SWAP_TOTAL=$v;; SwapFree:) sfree=$v;; esac; done < /proc/meminfo
  avail=${avail:-$((free+buf+cached))}; MEM_USED=$((MEM_TOTAL-avail)); MEM_PCT=$((100*MEM_USED/MEM_TOTAL)); SWAP_USED=$((SWAP_TOTAL-sfree)); SWAP_PCT=0; if ((SWAP_TOTAL)); then SWAP_PCT=$((100*SWAP_USED/SWAP_TOTAL)); fi
}
read_net(){ # totals in bytes over public interfaces
  local line n f ifs; NET_RX=0; NET_TX=0; ifs=" ${IFACES:=$(public_ifaces | xargs)} "
  while IFS= read -r line; do [[ $line == *:* ]] || continue; n=${line%%:*}; n=${n// /}; [[ $ifs == *" $n "* ]] || continue; read -ra f <<< "${line#*:}"; NET_RX=$((NET_RX+f[0])); NET_TX=$((NET_TX+f[8])); done < /proc/net/dev
}
read_io(){ # totals in bytes over whole disks
  local n f; IO_R=0; IO_W=0
  while read -ra f; do n=${f[2]}; if [[ $n =~ ^((s|v|xv|h)d[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$ ]]; then IO_R=$((IO_R+f[5]*512)); IO_W=$((IO_W+f[9]*512)); fi; done < /proc/diskstats
}
read_disk(){ read -r DISK_PCT DISK_USED DISK_TOTAL < <(df -Pk / | awk 'NR==2{sub(/%/,"",$5); print $5,$3,$2}'); }
read_load(){ read -r LOAD1 LOAD5 LOAD15 TASKS _ < /proc/loadavg; }
watched_services(){ # configured list, or whichever known services are enabled here
  local s w; w=$(conf_get WATCH_SERVICES); if [[ -n $w ]]; then tr ' ' '\n' <<< "$w"; return 0; fi; printf 'ssh\n'
  for s in ufw fail2ban docker containerd nginx apache2 caddy mysql mariadb postgresql redis-server php8.3-fpm php8.5-fpm cron; do if systemctl is-enabled --quiet "$s" 2>/dev/null; then printf '%s\n' "$s"; fi; done
}
# ufw.service can be inactive while the firewall is on, and ssh may be socket-activated.
svc_up(){ case $1 in ssh) is_active ssh.service || is_active ssh.socket;; ufw) ufw_active;; *) is_active "$1";; esac; }
metrics_sample(){ read_cpu; sleep 1; read_cpu; read_mem; read_disk; read_load; read_net; read_io; }
metrics_json(){
  local s out='' up _ up_=false; metrics_sample; read -r up _ < /proc/uptime
  while read -r s; do json_str "$s"; if svc_up "$s"; then up_=true; else up_=false; fi; out+="${out:+,}$OUT:$up_"; done < <(watched_services); json_str "$(hostname)"
  printf '{"host":%s,"time":%s,"uptime_s":%s,"cpu_pct":%s,"cpus":%s,"load":[%s,%s,%s],"mem_pct":%s,"mem_used_kb":%s,"mem_total_kb":%s,"swap_pct":%s,"disk_pct":%s,"disk_used_kb":%s,"disk_total_kb":%s,"net_rx_bytes":%s,"net_tx_bytes":%s,"disk_read_bytes":%s,"disk_write_bytes":%s,"services":{%s}}\n' \
    "$OUT" "$(date +%s)" "${up%.*}" "$CPU_PCT" "$(nproc)" "$LOAD1" "$LOAD5" "$LOAD15" "$MEM_PCT" "$MEM_USED" "$MEM_TOTAL" "$SWAP_PCT" "$DISK_PCT" "$DISK_USED" "$DISK_TOTAL" "$NET_RX" "$NET_TX" "$IO_R" "$IO_W" "$out"
}
curl_q(){ local s=${1//\\/\\\\}; OUT="\"${s//\"/\\\"}\""; }
notify(){ # TEXT : secrets go to curl on stdin, never on the command line
  local text token chat url kind proxy rc=0 sent=0 cfg j; text="[$(hostname)] $1"; token=$(conf_get TELEGRAM_TOKEN); chat=$(conf_get TELEGRAM_CHAT); url=$(conf_get WEBHOOK_URL); kind=$(conf_get WEBHOOK_KIND json); proxy=$(conf_get NOTIFY_PROXY)
  cfg=$'silent\nshow-error\nfail\nmax-time = 20\noutput = "/dev/null"\n'; if [[ -n $proxy ]]; then curl_q "$proxy"; cfg+="proxy = $OUT"$'\n'; fi
  if [[ -n $token && -n $chat ]]; then sent=1; curl_q "$(conf_get TELEGRAM_API https://api.telegram.org)/bot$token/sendMessage"; j="url = $OUT"; curl_q "chat_id=$chat"; j+=$'\n'"data-urlencode = $OUT"; curl_q "text=$text"; j+=$'\n'"data-urlencode = $OUT"; curl -K - <<< "$cfg$j" 2>> "$LOG" || rc=1; fi
  if [[ -n $url ]]; then sent=1; json_str "$text"; case $kind in discord) j="{\"content\":$OUT}";; slack|json) j="{\"text\":$OUT}";; *) j=$text;; esac; curl_q "$url"; url=$OUT; curl_q "$j"; j="url = $url"$'\n'"data-raw = $OUT"; if [[ $kind != ntfy ]]; then j+=$'\nheader = "Content-Type: application/json"'; fi; curl -K - <<< "$cfg$j" 2>> "$LOG" || rc=1; fi
  if ((!sent)); then return 2; fi; return "$rc"
}
alert(){ # KEY BREACHED(0/1) MESSAGE : fires once after N bad samples, then once on recovery
  local f=$VAR/alerts/${1//[^a-zA-Z0-9_.-]/_} n=0 fired=0 after
  if [[ -f $f ]]; then read -r n fired < "$f" || true; fi
  if (($2)); then n=$((n+1)); after=$(conf_get ALERT_AFTER 3); if ((n>=after && !fired)); then log "ALERT $3"; printf '%s ALERT %s\n' "$(date -Is)" "$3" >> "$VAR/alerts.log"; notify "ALERT: $3" || true; fired=1; fi; printf '%s %s\n' "$n" "$fired" > "$f"
  elif [[ -f $f ]]; then if ((fired)); then printf '%s RECOVERED %s\n' "$(date -Is)" "$1" >> "$VAR/alerts.log"; notify "RECOVERED: $1" || true; fi; rm -f "$f"; fi
}
monitor_run(){
  local h=$VAR/metrics.tsv s name days lim code keep bad; mkdir -p "$VAR/alerts"; metrics_sample
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$CPU_PCT" "$MEM_PCT" "$DISK_PCT" "$LOAD1" "$NET_RX" "$NET_TX" >> "$h"
  if [[ ! -f $VAR/.trimmed || -n $(find "$VAR/.trimmed" -mmin +1440) ]]; then keep=$(($(date +%s)-$(conf_get HISTORY_DAYS 30)*86400)); awk -F'\t' -v k="$keep" '$1>=k' "$h" > "$h.tmp" && mv "$h.tmp" "$h"; touch "$VAR/.trimmed"; fi
  lim=$(conf_get ALERT_CPU 90); alert cpu $((CPU_PCT>=lim)) "CPU at $CPU_PCT%"; lim=$(conf_get ALERT_MEM 90); alert memory $((MEM_PCT>=lim)) "Memory at $MEM_PCT%"; lim=$(conf_get ALERT_DISK 85); alert disk $((DISK_PCT>=lim)) "Disk / at $DISK_PCT%"
  while read -r s; do if svc_up "$s"; then bad=0; else bad=1; fi; alert "service-$s" "$bad" "Service $s is down"; done < <(watched_services)
  lim=$(conf_get ALERT_CERT_DAYS 14); while IFS=$'\t' read -r name days; do alert "certificate-$name" $((days<lim)) "Certificate $name expires in $days days"; done < <(cert_rows)
  for s in $(conf_get WATCH_URLS); do code=$(http_code "$s"); if [[ $code =~ ^[23] ]]; then bad=0; else bad=1; fi; alert "url-$s" "$bad" "$s answered ${code:-nothing}"; done
}
cmd_monitor(){
  local sub=${1:-status} hours v t c m d l rows=() cpu=() mem=() dsk=() w=60; shift || true
  case $sub in
    run) monitor_run ;;
    enable) need_lock; self_install; change_begin 'monitoring timer'; change_reloads systemd
      write_file /etc/systemd/system/server-guru-monitor.service 644 <<CONF
[Unit]
Description=Server Guru metrics and alerts
[Service]
Type=oneshot
ExecStart=$BIN monitor run
CONF
      write_file /etc/systemd/system/server-guru-monitor.timer 644 <<'CONF'
[Unit]
Description=Server Guru metrics every minute
[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
AccuracySec=5s
[Install]
WantedBy=timers.target
CONF
      mut systemctl daemon-reload; run 'Start monitoring' systemctl enable --now server-guru-monitor.timer; run 'Take first sample' systemctl start server-guru-monitor.service
      if [[ -z $(conf_get TELEGRAM_TOKEN)$(conf_get WEBHOOK_URL) ]]; then note 'No alert channel yet. Add one with: guru monitor telegram, or: guru monitor webhook URL'; fi ;;
    disable) run 'Stop monitoring' systemctl disable --now server-guru-monitor.timer ;;
    status) kv Collector "$(systemctl is-active server-guru-monitor.timer 2>/dev/null || true)"; kv Samples "$(if [[ -f $VAR/metrics.tsv ]]; then wc -l < "$VAR/metrics.tsv"; else echo 0; fi)"; kv Limits "CPU $(conf_get ALERT_CPU 90)%, memory $(conf_get ALERT_MEM 90)%, disk $(conf_get ALERT_DISK 85)%, certificates $(conf_get ALERT_CERT_DAYS 14) days"; kv Services "$(watched_services | xargs)"; kv URLs "$(conf_get WATCH_URLS none)"
      v=off; if [[ -n $(conf_get TELEGRAM_TOKEN) ]]; then v=configured; fi; kv Telegram "$v"; v=off; if [[ -n $(conf_get WEBHOOK_URL) ]]; then v=$(conf_get WEBHOOK_KIND json); fi; kv Webhook "$v"; if [[ -s $VAR/alerts.log ]]; then heading 'Recent alerts'; tail -n 10 "$VAR/alerts.log" | sed 's/^/  /'; fi ;;
    history)
      hours=${1:-24}; [[ $hours =~ ^[1-9][0-9]{0,3}$ ]] || die 'Hours must be a whole number.'; [[ -s $VAR/metrics.tsv ]] || die 'No history yet. Start it with: guru monitor enable'
      t=$(($(date +%s)-hours*3600)); mapfile -t rows < <(awk -F'\t' -v from="$t" -v span=$((hours*3600)) -v w=$w '$1>=from{b=int(($1-from)*w/span); if(b>=w)b=w-1; n[b]++; c[b]+=$2; m[b]+=$3; d[b]+=$4} END{for(i=0;i<w;i++) if(n[i]) printf "%d %d %d\n",c[i]/n[i],m[i]/n[i],d[i]/n[i]}' "$VAR/metrics.tsv")
      ((${#rows[@]})) || die 'No samples in that period.'; for v in "${rows[@]}"; do read -r c m d <<< "$v"; cpu+=("$c"); mem+=("$m"); dsk+=("$d"); done; heading "Last $hours hour(s), scale 0 to 100%"
      spark 100 "${cpu[@]}"; c=$OUT; spark 100 "${mem[@]}"; m=$OUT; spark 100 "${dsk[@]}"; d=$OUT
      awk -F'\t' -v from="$t" -v A="$c" -v B="$m" -v C="$d" '$1>=from{n++; for(i=2;i<=4;i++){s[i]+=$i; if(n==1||$i>x[i])x[i]=$i; if(n==1||$i<l[i])l[i]=$i}; if($5>L)L=$5; if(n>1){if($6>=r)R+=$6-r; if($7>=t)T+=$7-t}; r=$6; t=$7} END{N[2]="CPU";N[3]="MEM";N[4]="DISK";G[2]=A;G[3]=B;G[4]=C; for(i=2;i<=4;i++) printf "  %-5s %s  min %d%%  avg %d%%  max %d%%\n",N[i],G[i],l[i],s[i]/n,x[i]; printf "  Peak load %.2f, received %.1f MB, sent %.1f MB, %d samples\n",L,R/1048576,T/1048576,n}' "$VAR/metrics.tsv" ;;
    telegram) need t "${1:-}" 'Bot token'; need c "${2:-}" 'Chat ID'; [[ $t =~ ^[0-9]+:[A-Za-z0-9_-]+$ && $c =~ ^(-?[0-9]+|@[A-Za-z0-9_]+)$ ]] || die 'That token or chat ID is not valid.'; conf_set TELEGRAM_TOKEN "$t"; conf_set TELEGRAM_CHAT "$c"; ok 'Saved. Check it with: guru monitor test' ;;
    webhook) need v "${1:-}" 'Webhook URL'; need t "${2:-}" 'Kind: json, slack, discord or ntfy' json; [[ $v =~ ^https?://[^[:space:]]+$ && $t =~ ^(json|slack|discord|ntfy)$ ]] || die 'Invalid URL or kind.'; conf_set WEBHOOK_URL "$v"; conf_set WEBHOOK_KIND "$t"; ok 'Saved. Check it with: guru monitor test' ;;
    test) l=0; notify 'Test message from Server Guru' || l=$?; case $l in 0) ok 'Test message sent.';; 2) die 'No alert channel is configured.';; *) die "Sending failed. See $LOG";; esac ;;
    watch) need v "${1:-}" 'URL to check every minute'; [[ $v =~ ^https?://[^[:space:]\'\"]+$ ]] || die 'Invalid URL.'; c=$(conf_get WATCH_URLS); [[ " $c " != *" $v "* ]] || die 'Already watched.'; conf_set WATCH_URLS "${c:+$c }$v"; ok "Watching $v" ;;
    unwatch) need v "${1:-}" 'URL'; c=''; for t in $(conf_get WATCH_URLS); do if [[ $t != "$v" ]]; then c+="${c:+ }$t"; fi; done; conf_set WATCH_URLS "$c"; ok "No longer watching $v" ;;
    *) usage_die 'Usage: guru monitor status | enable | disable | history [HOURS] | telegram [TOKEN CHAT] | webhook URL KIND | test | watch|unwatch URL' ;;
  esac
}

# ───────────────────────────── 13. Audit ─────────────────────────────

chk(){ CHK_S+=("$1"); CHK_T+=("$2"); CHK_F+=("${3:-}"); }
audit_collect(){
  local v p u n name days clean=1 pub; CHK_S=(); CHK_T=(); CHK_F=()
  if have sshd; then ssh_load
    if [[ $SSH_PASS == no && $(ssh_get kbdinteractiveauthentication) == no ]]; then chk pass 'SSH accepts keys only'; else chk fail 'SSH accepts passwords' 'ssh harden'; fi
    case $SSH_ROOT in no) chk pass 'Root cannot log in over SSH';; *password|forced*) chk warn 'Root can log in over SSH with a key' 'ssh harden';; *) chk fail 'Root can log in over SSH with a password' 'ssh harden';; esac
    if [[ -n $SSH_ALLOW ]]; then chk pass "SSH admits only: $SSH_ALLOW"; else chk warn 'SSH has no list of allowed users' 'ssh harden'; fi
    if [[ " $SSH_PORTS " == *' 22 '* ]]; then chk info 'SSH is on port 22; another port cuts log noise but is not protection by itself' 'ssh port'; fi
  fi
  if ufw_active; then chk pass 'Firewall is active'; v=$(ufw status verbose); if grep -q 'deny (incoming)' <<< "$v"; then chk pass 'Incoming traffic is denied by default'; else chk fail 'Firewall allows incoming traffic by default' 'firewall enable'; fi; else chk fail 'Firewall is off' 'firewall enable'; fi
  if fail2ban-client status sshd >/dev/null 2>&1; then chk pass 'Fail2Ban protects SSH'; p=$(f2b_get port ''); if [[ -n $p && ",$p," != *",${SSH_PORTS%% *},"* ]]; then chk fail "Fail2Ban guards port $p but SSH is on $SSH_PORTS" 'fail2ban install'; fi; else chk warn 'Fail2Ban does not protect SSH' 'fail2ban install'; fi
  v=$(apt-config dump APT::Periodic::Unattended-Upgrade 2>/dev/null || true); if [[ $v == *'"1"'* ]] && pkg_installed unattended-upgrades; then chk pass 'Security updates install automatically'; else chk warn 'Automatic security updates are off' 'system auto-updates on'; fi
  updates_pending; if ((UPD_SEC)); then chk fail "$UPD_SEC security update(s) waiting" 'system upgrade'; elif ((UPD_ALL)); then chk info "$UPD_ALL update(s) waiting" 'system upgrade'; else chk pass 'Packages are up to date'; fi
  if [[ -f /run/reboot-required ]]; then chk warn 'A reboot is needed to finish updates' 'system reboot'; fi
  v=$(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd | xargs); if [[ -n $v ]]; then chk fail "Extra accounts with root rights (UID 0): $v"; else chk pass 'Only root has UID 0'; fi
  v=$(awk -F: '$2==""{print $1}' /etc/shadow | xargs); if [[ -n $v ]]; then chk fail "Accounts with an empty password: $v" "user passwd ${v%% *}"; else chk pass 'No account has an empty password'; fi
  pub=$(public_listeners); while read -r _ p u; do case $p in 3306|5432|6379|27017|9200|11211|2375|3389) clean=0; chk fail "$u on port $p listens on all interfaces";; esac; done <<< "$pub"; if ((clean)); then chk pass 'No database or Docker API listens publicly'; fi
  if have docker && docker info >/dev/null 2>&1; then
    v=$(docker_public | cut -f1 | xargs); if [[ -n $v ]]; then chk warn "Containers published past the firewall: $v" 'docker exposed'; else chk pass 'No container is published past the firewall'; fi
    v=$(docker info -f '{{.LoggingDriver}}'); if [[ $v == json-file ]] && ! grep -qs max-size /etc/docker/daemon.json; then chk warn 'Docker logs can fill the disk' 'docker defaults'; else chk pass 'Docker logs are bounded'; fi
    v=$(docker ps -a --format '{{.Names}} {{.Status}}' | awk '/Restarting|\(unhealthy\)/{print $1}' | xargs); if [[ -n $v ]]; then chk fail "Unhealthy or restarting containers: $v" "docker logs ${v%% *}"; fi
  fi
  if have nginx; then if nginx -t >/dev/null 2>&1; then chk pass 'Nginx configuration is valid'; else chk fail 'Nginx configuration is broken' 'nginx test'; fi; fi
  while IFS=$'\t' read -r name days; do if ((days<7)); then chk fail "Certificate $name expires in $days days" 'ssl renew'; elif ((days<21)); then chk warn "Certificate $name expires in $days days" 'ssl renew'; else chk pass "Certificate $name is valid for $days days"; fi; done < <(cert_rows)
  read_disk; if ((DISK_PCT>=90)); then chk fail "Disk / is $DISK_PCT% full" 'system clean'; elif ((DISK_PCT>=80)); then chk warn "Disk / is $DISK_PCT% full" 'system clean'; else chk pass "Disk / is $DISK_PCT% full"; fi
  n=$(df -Pi / | awk 'NR==2{sub(/%/,"",$5); print $5+0}'); if ((n>=85)); then chk fail "Inodes on / are $n% used"; fi
  read_mem; if ((MEM_TOTAL<2200000 && SWAP_TOTAL==0)) && ! in_container; then chk warn 'Little memory and no swap' 'swap set 2G'; fi
  v=$(systemctl --failed --no-legend --plain | awk '{print $1}' | xargs); if [[ -n $v ]]; then chk fail "Failed units: $v" "service status ${v%% *}"; else chk pass 'No failed units'; fi
  while read -r u; do if ! svc_up "$u"; then chk fail "Service $u is down" "service restart $u"; fi; done < <(watched_services)
  if [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]]; then chk pass 'Clock is synchronized'; elif ! in_container; then chk warn 'Clock is not synchronized'; fi
  v=$(find "$BK" -maxdepth 1 -name '*.tar.gz' -mtime -8 -print -quit 2>/dev/null || true); if [[ -n $v ]]; then chk pass 'A backup exists from the last week'; else chk warn 'No backup from the last week' 'backup create'; fi
}
cmd_audit(){
  local i c f=0 w=0 p=0 score out='' fix=0 tried=' ' argv=(); if [[ ${1:-} == --fix ]]; then fix=1; interactive || die 'audit --fix needs a terminal.'; elif (($#)); then usage_die 'Usage: guru audit [--fix] [--json]'; fi
  audit_collect; for c in "${CHK_S[@]}"; do case $c in pass) p=$((p+1));; warn) w=$((w+1));; fail) f=$((f+1));; esac; done; score=$(((p*100+w*50)/(p+w+f)))
  if ((f)); then DIED=2; fi
  if ((JSON)); then for i in "${!CHK_S[@]}"; do json_str "${CHK_T[i]}"; c=$OUT; json_str "${CHK_F[i]:+guru ${CHK_F[i]}}"; out+="${out:+,}{\"status\":\"${CHK_S[i]}\",\"check\":$c,\"fix\":$OUT}"; done; printf '{"score":%s,"pass":%s,"warn":%s,"fail":%s,"checks":[%s]}\n' "$score" "$p" "$w" "$f" "$out"; return $((f>0)); fi
  heading "Audit of $(hostname)"
  for c in fail warn info pass; do for i in "${!CHK_S[@]}"; do [[ ${CHK_S[i]} == "$c" ]] || continue
    case $c in fail) printf '  %s%s%s %s' "$R" "$S_BAD" "$N" "${CHK_T[i]}";; warn) printf '  %s%s%s %s' "$Y" "$S_WARN" "$N" "${CHK_T[i]}";; info) printf '  %s%s %s%s' "$D" "$S_OFF" "${CHK_T[i]}" "$N";; pass) printf '  %s%s%s %s' "$G" "$S_OK" "$N" "${CHK_T[i]}";; esac
    if [[ -n ${CHK_F[i]} ]]; then printf '  %sguru %s%s' "$A" "${CHK_F[i]}" "$N"; fi; printf '\n'; done; done
  level_color $((100-score)) 20 40; printf '\n  Score %s%s/100%s   %s failed, %s warnings, %s passed\n' "$OUT" "$score" "$N" "$f" "$w" "$p"
  if ((fix)); then
    for i in "${!CHK_S[@]}"; do
      c=${CHK_F[i]}; [[ ${CHK_S[i]} =~ ^(fail|warn)$ && -n $c && $c != 'system reboot' && $tried != *"|$c|"* ]] || continue
      heading "${CHK_T[i]}"; tried+="|$c|"; if confirm "Run: guru $c?"; then read -ra argv <<< "$c"; "$BASH" "$SELF" "${argv[@]}" || warn 'That fix did not complete.'; fi
    done; note 'Run guru audit again to see the new score.'
  fi
  return $((f>0))
}

# ─────────────────────────── 14. Dashboard ───────────────────────────

VIEWS=(Overview Processes Docker Security Services Logs)
put(){ mv -f "$DASH/.new" "$DASH/$1"; }
collect_fast(){ # slow commands run here, in the background, so the screen never waits for them
  local s p n lvl
  while read -r s; do if svc_up "$s"; then printf '%s\tup\n' "$s"; else printf '%s\tdown\n' "$s"; fi; done < <(watched_services) > "$DASH/.new"; put services
  { systemctl --failed --no-legend --plain | awk '{print $1}'; } > "$DASH/.new"; put failed
  public_listeners > "$DASH/.new"; put listeners
  who > "$DASH/.new"; put sessions
  { if ufw_active; then echo 'ufw active'; elif have ufw; then echo 'ufw off'; else echo 'ufw missing'; fi
    s=$(fail2ban-client status sshd 2>/dev/null || true); if [[ -n $s ]]; then printf 'banned %s\n' "$(sed -n 's/.*Currently banned:[[:space:]]*//p' <<< "$s")"; printf 'total %s\n' "$(sed -n 's/.*Total banned:[[:space:]]*//p' <<< "$s")"; printf 'list %s\n' "$(sed -n 's/.*Banned IP list:[[:space:]]*//p' <<< "$s")"; else echo 'banned off'; fi; } > "$DASH/.new"; put security
  if have docker; then
    timeout 8 docker ps -a --format '{{.Names}}\t{{.State}}\t{{.Status}}\t{{.Image}}' > "$DASH/.ps" 2>/dev/null || echo '!' > "$DASH/.ps"; timeout 12 docker stats --no-stream --format '{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' > "$DASH/.st" 2>/dev/null || true
    awk -F'\t' 'NR==FNR{c[$1]=$2; m[$1]=$3; next}{print $1"\t"$2"\t"$3"\t"$4"\t"(c[$1]?c[$1]:"-")"\t"(m[$1]?m[$1]:"-")}' "$DASH/.st" "$DASH/.ps" > "$DASH/.new"; put docker
  fi
  journalctl -q -p warning -n 60 --no-pager -o short 2>/dev/null > "$DASH/.new" || true; put logs
}
collect_slow(){
  local s; s=$(journalctl -q --since -24h -t sshd -t sshd-session -o cat 2>/dev/null | grep -cE '^(Failed|Invalid user|Connection closed by authenticating)' || true); echo "${s:-0}" > "$DASH/.new"; put badlogins
  cert_rows > "$DASH/.new"; put certs; updates_pending; echo "$UPD_ALL $UPD_SEC" > "$DASH/.new"; put updates
}
attention(){ # fills ATT with "level|text|fix"
  local s all sec name days; ATT=()
  if ((DISK_PCT>=85)); then ATT+=("bad|Disk / is $DISK_PCT% full|system clean"); fi; if ((MEM_PCT>=90)); then ATT+=("bad|Memory is $MEM_PCT% used|dashboard, view 2"); fi
  if [[ -s $DASH/services ]]; then while IFS=$'\t' read -r name s; do if [[ $s == down ]]; then ATT+=("bad|$name is down|service restart $name"); fi; done < "$DASH/services"; fi
  if [[ -s $DASH/failed ]]; then while read -r s; do ATT+=("bad|Unit $s failed|service logs $s"); done < "$DASH/failed"; fi
  if [[ -f $DASH/security ]]; then read -r _ s < "$DASH/security"; if [[ $s != active ]]; then ATT+=("bad|Firewall is $s|firewall enable"); fi; fi
  if [[ -s $DASH/docker ]]; then while IFS=$'\t' read -r name s days _; do if [[ $s == restarting || $days == *unhealthy* ]]; then ATT+=("bad|Container $name: $days|docker logs $name"); fi; done < "$DASH/docker"; fi
  if [[ -s $DASH/certs ]]; then while IFS=$'\t' read -r name days; do if ((days<21)); then ATT+=("warn|Certificate $name expires in $days days|ssl renew"); fi; done < "$DASH/certs"; fi
  if [[ -s $DASH/updates ]]; then read -r all sec < "$DASH/updates"; if ((sec)); then ATT+=("warn|$sec security updates waiting|system upgrade"); elif ((all)); then ATT+=("info|$all updates waiting|system upgrade"); fi; fi
  if [[ -f /run/reboot-required ]]; then ATT+=('warn|Reboot needed to finish updates|system reboot'); fi
}
proc_scan(){ # PROWS: pid cpu*10 rss_kb comm ; CPU is per core, like top
  local f line pid comm rest a t d dt=${CPU_DT:-0} cpus=$CPUS out=''; declare -gA PN=()
  for f in /proc/[0-9]*/stat; do
    { IFS= read -r line < "$f"; } 2>/dev/null || continue
    pid=${line%% *}; comm=${line#*(}; comm=${comm%)*}; rest=${line##*) }; read -ra a <<< "$rest"; t=$((a[11]+a[12])); PN[$pid]=$t
    d=0; if [[ -n ${PT[$pid]:-} ]] && ((dt>0)); then d=$(((t-PT[$pid])*1000*cpus/dt)); fi; ((a[21]>0)) || continue
    out+="$pid $d $((a[21]*PAGE_KB)) $comm"$'\n'
  done
  PT=(); for pid in "${!PN[@]}"; do PT[$pid]=${PN[$pid]}; done
  PROWS=$(sort -k"$1","$1"rn <<< "$out" | awk 'NF' | awk -v n="$2" 'NR<=n')
}
fl(){ F+=("$1"); }
rule(){ repeat "$S_LINE" "$COLS"; fl "$D$OUT$N"; }
section(){ fl ''; fl " $B$1$N${2:+  $D$2$N}"; }
gauge(){ # LABEL PCT DETAIL HISTORY_ARRAY
  local w=$((COLS/4)) s='' room; local -n hist=$4; ((w>30)) && w=30; ((w<10)) && w=10
  room=$((COLS-w-14-38)); ((room>60)) && room=60; if ((room>=8 && !ONCE)); then if ((${#hist[@]}>room)); then spark 100 "${hist[@]: -room}"; else spark 100 "${hist[@]}"; fi; pad "$OUT" "$room"; s="$D$OUT$N  "; fi
  bar "$2" "$w"; local b=$OUT; printf -v OUT ' %-5s %s %3d%%  %s%s' "$1" "$b" "$2" "$s" "$3"; fl "$OUT"
}
push_hist(){ local -n h=$1; h+=("$2"); if ((${#h[@]}>120)); then h=("${h[@]: -120}"); fi; }
sample(){
  local now dt rx=${NET_RX:-} tx=${NET_TX:-} r=${IO_R:-} w=${IO_W:-}; read_cpu; read_mem; read_load; read_net; read_io; read_disk
  now=${EPOCHREALTIME/./}; dt=$((now-${T_PREV:-now})); T_PREV=$now; RX_S=0; TX_S=0; RD_S=0; WR_S=0
  if ((dt>0)) && [[ -n $rx ]]; then RX_S=$(((NET_RX-rx)*1000000/dt)); TX_S=$(((NET_TX-tx)*1000000/dt)); RD_S=$(((IO_R-r)*1000000/dt)); WR_S=$(((IO_W-w)*1000000/dt)); push_hist H_CPU "$CPU_PCT"; push_hist H_NET $((RX_S+TX_S)); fi; push_hist H_MEM "$MEM_PCT"
}
proc_table(){ # ROWS
  local pid cpu rss comm user; proc_scan "$SORT" "$1"; fl "$D    PID  USER           CPU%     MEMORY  COMMAND$N"
  while read -r pid cpu rss comm; do [[ -n $pid ]] || continue; user=$(stat -c %U "/proc/$pid" 2>/dev/null || echo '?'); pad "$user" 13; user=$OUT; hbytes $((rss*1024)); printf -v OUT '%7s  %s %4d.%d %10s  %s' "$pid" "$user" $((cpu/10)) $((cpu%10)) "$OUT" "$comm"; fl "$OUT"; done <<< "$PROWS"
}
view_1(){
  local a b line name s lvl text fix col c=0 room
  hbytes $((MEM_USED*1024)); a=$OUT; hbytes $((MEM_TOTAL*1024)); b=$OUT; gauge CPU "$CPU_PCT" "$CPUS cores, load $LOAD1 $LOAD5 $LOAD15" H_CPU; gauge MEM "$MEM_PCT" "$a of $b" H_MEM
  if ((SWAP_TOTAL)); then hbytes $((SWAP_USED*1024)); a=$OUT; hbytes $((SWAP_TOTAL*1024)); gauge SWAP "$SWAP_PCT" "$a of $OUT" NONE; else fl " SWAP  ${D}none$N"; fi
  hbytes $((DISK_USED*1024)); a=$OUT; hbytes $((DISK_TOTAL*1024)); gauge DISK "$DISK_PCT" "$a of $OUT on /" NONE
  hbytes "$RX_S"; pad "$S_DOWN $OUT/s" 14; a=$OUT; hbytes "$TX_S"; pad "$S_UP $OUT/s" 14; b=$OUT; room=$((COLS-40)); ((room>60)) && room=60; s=''; if ((room>=8 && !ONCE && ${#H_NET[@]})); then if ((${#H_NET[@]}>room)); then spark 0 "${H_NET[@]: -room}"; else spark 0 "${H_NET[@]}"; fi; s="$D$OUT$N"; fi; fl " NET   $a $b $s"
  hbytes "$RD_S"; pad "read $OUT/s" 18; a=$OUT; hbytes "$WR_S"; fl " I/O   $a write $OUT/s"
  attention; section 'Needs attention'; if ((${#ATT[@]}==0)); then if [[ -f $DASH/updates ]]; then fl "  $G$S_OK$N Nothing right now"; else fl "  ${D}Checking$S_ELL$N"; fi; fi
  for line in "${ATT[@]:0:6}"; do IFS='|' read -r lvl text fix <<< "$line"; case $lvl in bad) a="$R$S_BAD$N";; warn) a="$Y$S_WARN$N";; *) a="$D$S_OFF$N";; esac; fl "  $a $text  ${A}guru $fix$N"; done; if ((${#ATT[@]}>6)); then fl "  $D+$((${#ATT[@]}-6)) more: guru audit$N"; fi
  section Services; line=' '; if [[ -s $DASH/services ]]; then while IFS=$'\t' read -r name s; do if ((c+${#name}+4>COLS)); then fl "$line"; line=' '; c=0; fi; if [[ $s == up ]]; then col="$G$S_OK$N"; else col="$R$S_BAD$N"; fi; line+=" $col $name "; c=$((c+${#name}+4)); done < "$DASH/services"; else line+=" ${D}Checking$S_ELL$N"; fi; fl "$line"
  room=$((ROWS-${#F[@]}-4)); ((ONCE)) && room=5; if ((room>0)); then section 'Top processes' "by $([[ $SORT == 2 ]] && echo CPU || echo memory)"; proc_table $((room>10?10:room)); fi
}
view_2(){ section Processes "${TASKS#*/} tasks, sorted by $([[ $SORT == 2 ]] && echo CPU || echo memory)"; proc_table $((ROWS-8)); }
view_3(){
  local n st s img cpu mem g i=0; section Containers; if ! have docker; then fl "  Docker is not installed. Run: ${A}guru docker install$N"; return 0; fi; if [[ ! -f $DASH/docker ]]; then fl "  ${D}Checking$S_ELL$N"; return 0; fi
  if [[ $(<"$DASH/docker") == '!'* ]]; then fl "  $R$S_BAD$N The Docker daemon is not answering. Run: ${A}guru service status docker$N"; return 0; fi
  if [[ ! -s $DASH/docker ]]; then fl '  No containers yet. Anything you start will appear here.'; return 0; fi
  fl "$D    NAME                     CPU       MEMORY                 STATUS                    IMAGE$N"
  while IFS=$'\t' read -r n st s img cpu mem; do ((i<ROWS-9)) || break; i=$((i+1)); case $st in running) g="$G$S_OK$N"; if [[ $s == *unhealthy* ]]; then g="$R$S_BAD$N"; fi;; restarting|dead) g="$R$S_BAD$N";; *) g="$D$S_OFF$N";; esac; pad "$n" 24; n=$OUT; pad "$cpu" 9; cpu=$OUT; pad "$mem" 22; mem=$OUT; pad "$s" 25; fl "  $g $n $cpu $mem $OUT $img"; done < "$DASH/docker"
}
view_4(){
  local k v bad='?'; section 'Access'; if [[ -s $DASH/badlogins ]]; then bad=$(<"$DASH/badlogins"); fi
  if [[ -f $DASH/security ]]; then while read -r k v; do case $k in ufw) if [[ $v == active ]]; then fl "  $G$S_OK$N Firewall active"; else fl "  $R$S_BAD$N Firewall $v  ${A}guru firewall enable$N"; fi;; banned) if [[ $v == off ]]; then fl "  $Y$S_WARN$N Fail2Ban is not guarding SSH  ${A}guru fail2ban install$N"; else fl "  $G$S_OK$N Fail2Ban: $v banned now"; fi;; total) fl "  $D$S_OFF$N $v bans since it started";; list) if [[ -n $v ]]; then fl "    $D$v$N"; fi;; esac; done < "$DASH/security"; fi
  fl "  $D$S_OFF$N $bad rejected SSH attempts in 24 hours"; section Sessions; if [[ -s $DASH/sessions ]]; then while IFS= read -r v; do fl "  $v"; done < "$DASH/sessions"; else fl "  ${D}Nobody is logged in$N"; fi
  section 'Listening publicly' 'protocol, port, process'; if [[ -s $DASH/listeners ]]; then while read -r k v bad; do pad "$k" 5; k=$OUT; pad "$v" 7; fl "  $k $OUT $bad"; done < "$DASH/listeners"; fi
}
view_5(){
  local n s; section 'Watched services'; if [[ -s $DASH/services ]]; then while IFS=$'\t' read -r n s; do if [[ $s == up ]]; then fl "  $G$S_OK$N $n"; else fl "  $R$S_BAD$N $n  ${A}guru service logs $n$N"; fi; done < "$DASH/services"; fi
  section 'Failed units'; if [[ -s $DASH/failed ]]; then while read -r n; do fl "  $R$S_BAD$N $n"; done < "$DASH/failed"; else fl "  ${D}None$N"; fi
  section Certificates; if [[ -s $DASH/certs ]]; then while IFS=$'\t' read -r n s; do level_color $((100-s)) 79 93; pad "$n" 40; fl "  $n${OUT:${#n}} $s days left"; done < "$DASH/certs"; else fl "  ${D}None. Issue one with: guru ssl issue DOMAIN$N"; fi
}
view_6(){ local l lines=(); section 'Journal' 'warnings and errors, newest last'; if [[ -s $DASH/logs ]]; then mapfile -t lines < <(tail -n $((ROWS-8)) "$DASH/logs"); for l in "${lines[@]}"; do fl " ${l//[$'\001'-$'\037']/ }"; done; else fl "  ${D}No warnings in the journal$N"; fi; }
frame(){ # VIEW
  local i tabs='' up _ left right; F=(); read -r up _ < /proc/uptime; hsecs "${up%.*}"; left=" $HOSTNAME  $OS_NAME, up $OUT"; printf -v right '%(%H:%M:%S %Z)T ' -1; pad "$left" $((COLS-${#right})); fl "$B$OUT$N$D$right$N"
  if ((!ONCE)); then for i in "${!VIEWS[@]}"; do if ((i+1==$1)); then tabs+="$INV $((i+1)) ${VIEWS[i]} $N"; else tabs+="$D $((i+1)) $N${VIEWS[i]} "; fi; done; fl "$tabs"; fi; rule; "view_$1"
}
term_size(){ local s; s=$(stty size 2>/dev/null || true); ROWS=${s% *}; COLS=${s#* }; [[ $ROWS =~ ^[1-9][0-9]*$ ]] || ROWS=24; [[ $COLS =~ ^[1-9][0-9]*$ ]] || COLS=80; }
tui_on(){ TTY_SAVED=$(stty -g); TUI=1; stty -echo; printf '\e[?1049h\e[?25l\e[?7l\e[2J'; }
tui_off(){ printf '\e[?7h\e[?25h\e[?1049l'; stty "$TTY_SAVED"; TUI=0; }
read_key(){ # TIMEOUT : sets KEY; returns 1 on timeout, exits when the terminal is gone
  local rc=0 rest=''; KEY=''; IFS= read -rsn1 -t "$1" KEY || rc=$?; if ((rc>128)); then return 1; elif ((rc)); then exit 0; fi
  if [[ $KEY == $'\e' ]]; then IFS= read -rsn2 -t .05 rest || true; case $rest in '[A'|OA) KEY=up;; '[B'|OB) KEY=down;; '[C'|OC) KEY=right;; '[D'|OD) KEY=left;; '') KEY=esc;; *) KEY=other;; esac; elif [[ -z $KEY || $KEY == $'\r' ]]; then KEY=enter; fi
}
cmd_dashboard(){
  local view=1 every=2 paused=0 out i PRETTY_NAME=''; ONCE=0; SORT=2
  while (($#)); do case $1 in --once) ONCE=1; shift;; --interval) every=${2:-}; [[ $every =~ ^[1-9][0-9]?$ ]] || die 'Interval must be 1 to 99 seconds.'; shift 2;; *) usage_die 'Usage: guru dashboard [--once] [--interval SECONDS]';; esac; done
  . /etc/os-release; OS_NAME=$PRETTY_NAME; CPUS=$(nproc); PAGE_KB=$(($(getconf PAGESIZE)/1024)); DASH=$TMPD/dash; mkdir -p "$DASH"; NONE=(); H_CPU=(); H_MEM=(); H_NET=(); HOSTNAME=$(hostname); declare -gA PT=()
  if ((ONCE)); then COLS=${COLUMNS:-100}; if [[ -t 1 ]]; then term_size; fi; ROWS=60; collect_fast; collect_slow; sample; proc_scan 2 1; sleep 1; sample; frame 1; printf '%s\n' "${F[@]}"; return 0; fi
  interactive || die 'The live dashboard needs a terminal. Use: guru dashboard --once'
  ( trap - EXIT ERR INT TERM HUP; set +e; n=0; while :; do if ((n%60==0)); then collect_slow; fi; collect_fast; n=$((n+1)); sleep 5; done ) </dev/null >/dev/null 2>&1 9>&- & COLLECTOR=$!
  tui_on; sample; proc_scan 2 1
  while :; do
    term_size; if ((!paused)); then sample; fi; frame "$view"; out=$'\e[H'
    for ((i=0;i<ROWS-1;i++)); do out+="${F[i]:-}"$'\e[K\n'; done; printf '%s %s1-6%s view  %ss%s sort  %s+ -%s refresh %ss  %sp%s %s  %sq%s quit\e[K' "$out" "$B" "$N" "$B" "$N" "$B" "$N" "$every" "$B" "$N" "$( ((paused)) && echo "${Y}paused$N" || echo pause)" "$B" "$N"
    if read_key "$every"; then case $KEY in [1-6]) view=$KEY;; right) view=$((view%6+1));; left) view=$(((view+4)%6+1));; s) SORT=$((5-SORT));; +|=) if ((every<60)); then every=$((every+1)); fi;; -) if ((every>1)); then every=$((every-1)); fi;; p) paused=$((1-paused));; q|esc) break;; esac; fi
  done
  tui_off
}
cmd_status(){
  local s v; if ((JSON)); then metrics_json; return 0; fi; sys_info; heading Services; while read -r s; do if svc_up "$s"; then printf '  %s%s%s %s\n' "$G" "$S_OK" "$N" "$s"; else printf '  %s%s%s %s is down\n' "$R" "$S_BAD" "$N" "$s"; fi; done < <(watched_services)
  heading Security; if have sshd; then ssh_load; kv SSH "port $SSH_PORTS, root login $SSH_ROOT, password login $SSH_PASS"; fi; if ufw_active; then v=active; else v=off; fi; kv Firewall "$v"; kv 'Full check' 'guru audit'
}
cmd_logs(){ case ${1:-errors} in errors) journalctl -p err -n "${2:-60}" --no-pager ;; auth) journalctl -t sshd -t sshd-session -t sudo -n "${2:-60}" --no-pager ;; guru) tail -n "${2:-60}" /var/log/server-guru.log ;; *) usage_die 'Usage: guru logs [errors|auth|guru] [LINES]' ;; esac; }

# ─────────────────────────── 15. Setup wizard ─────────────────────────

STEP=0
phase(){ STEP=$((STEP+1)); repeat "$S_FULL" "$STEP"; local a=$OUT; repeat "$S_EMPTY" $((9-STEP)); printf '\n%s%s%s%s%s  %sStep %s of 9: %s%s\n' "$A" "$a" "$D" "$OUT" "$N" "$B" "$STEP" "$*" "$N"; log "PHASE $STEP $*"; }
ask_until(){ # VAR VALIDATOR ERROR PROMPT [DEFAULT]
  while :; do ask "$4" "${5:-}"; if "$2" "$REPLY"; then printf -v "$1" '%s' "$REPLY"; return 0; fi; warn "$3"; done
}
v_yesno(){ [[ ${1,,} =~ ^(y|yes|n|no)$ ]]; }
v_user(){ valid_user "$1" && [[ $1 != root ]]; }
v_sshport(){ valid_port "$1" && ((10#$1==22 || 10#$1>=1024)) && { [[ " $SSH_PORTS " == *" $((10#$1)) "* ]] || ! listen "$((10#$1))"; }; }
v_alias(){ [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]]; }
v_hostopt(){ [[ -z $1 ]] || { valid_host "$1" && ((${#1}<=63)); }; }
v_source(){ [[ $1 == official || $1 == ubuntu ]]; }
v_https(){ [[ $1 =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?(/[a-zA-Z0-9._/-]*)?$ ]]; }
v_keyopt(){ valid_pubkey "$1" || { [[ -z $1 ]] && id "$USERNAME" >/dev/null 2>&1 && (($(key_count "$USERNAME")>0)); }; }
v_host(){ valid_host "$1" || valid_ip "$1"; }
cmd_setup(){
  local iran=0 port alias_ host newhost tz key src=ubuntu mirror='' aptm='' dgroup=0 rcl=0 upg=0 swap=0 tune=0 mon=0 had_docker=0 had_nginx=0 users u issues=0 dir filter args=() live=true REPLY2
  (($#==0)) || usage_die 'Usage: guru setup'; ((!DRY)) || die 'Setup has no dry run. Individual commands do, for example: guru --dry-run docker defaults'
  interactive || die 'Setup needs a real terminal.'; need_supported; need_lock; ssh_load
  phase 'Check this server and choose settings'; sys_info
  if have docker; then had_docker=1; note 'Docker is already installed. It will be kept as it is.'; fi; if have nginx; then had_nginx=1; note 'Nginx is already installed. Its sites will be kept.'; fi
  if [[ $SSH_PORTS != 22 || -n $SSH_ALLOW ]]; then note "SSH is already customized: port $SSH_PORTS${SSH_ALLOW:+, users $SSH_ALLOW}"; fi
  say ''; confirm 'Does your provider offer a recovery console, and can you open it?' || die 'Make sure you have console access first. It is the last resort if SSH breaks.'
  ask_until REPLY2 v_yesno 'Answer yes or no.' 'Is the server in Iran? (yes/no)' no; if [[ ${REPLY2,,} == y* ]]; then iran=1; fi
  ssh_pick_user; [[ $OUT != root ]] || OUT=''; ask_until USERNAME v_user 'Use lowercase letters, digits, - and _. Not root.' 'Admin username' "${OUT:-deploy}"
  ask_until port v_sshport 'Use a free port: 22, or 1024 to 65535.' 'SSH port' "$(if [[ $SSH_PORTS == 22 ]]; then echo 48222; else echo "${SSH_PORTS%% *}"; fi)"; port=$((10#$port))
  ask_until alias_ v_alias 'Use letters, digits, dots and dashes.' 'Short name for this server in your SSH config' vps; ask_until host v_host 'Enter an IP address or DNS name.' 'Public IP or DNS name' "$(local_ip)"; export GURU_HOST=$host
  ask_until newhost v_hostopt 'Invalid hostname.' 'Server hostname (empty keeps the current one)' ''; ask_until tz valid_tz 'Unknown timezone. Example: Europe/Berlin' 'Timezone' "$(timedatectl show -p Timezone --value 2>/dev/null | sed 's#^Etc/UTC$#UTC#')"
  ask_until key v_keyopt 'Paste one public key line, such as ssh-ed25519 AAAA... (empty only if the user already has a key).' 'Your PUBLIC SSH key' ''
  if ((!had_docker)); then if confirm "Let $USERNAME use Docker without sudo? (equivalent to root)"; then dgroup=1; fi; fi
  if confirm 'Install rclone for off-site backups?'; then rcl=1; fi; if confirm 'Upgrade all installed packages now?'; then upg=1; fi
  if ! in_container; then if [[ -z $(swapon --show --noheadings) ]] && confirm 'No swap found. Create a 2 GB swap file?'; then swap=1; fi; if confirm 'Apply BBR networking and kernel hardening?'; then tune=1; fi; fi
  if confirm 'Record metrics every minute and watch for problems?'; then mon=1; fi
  if ((iran)); then
    if ((!had_docker)); then ask_until mirror v_https 'Enter an HTTPS address.' 'Docker Hub mirror' https://docker.arvancloud.ir; mirror=${mirror%/}; fi
    if confirm 'Replace the official Ubuntu package servers with a domestic mirror?'; then ask_until aptm v_https 'Enter an HTTPS address.' 'Ubuntu mirror' https://mirror.mihanwebhost.com/ubuntu; fi
  elif ((!had_docker)); then ask_until src v_source 'Type official or ubuntu.' 'Docker packages from (official/ubuntu)' official; fi
  # Existing users keep their access unless told otherwise.
  users=$USERNAME; for u in $SSH_ALLOW $(login_users); do if [[ $u != root && " $users " != *" $u "* ]] && { [[ " $SSH_ALLOW " == *" $u "* ]] || { [[ -z $SSH_ALLOW ]] && (($(key_count "$u")>0)); }; }; then if confirm "Keep SSH access for existing user $u?"; then users+=" $u"; fi; fi; done
  heading 'Plan'; kv Server "$host${newhost:+, renamed to $newhost}, timezone $tz"; kv SSH "port $port, keys only, no root, users: $users"; kv Docker "$( ((had_docker)) && echo 'keep existing' || echo "$src packages${mirror:+, mirror $mirror}")"; kv Nginx "$( ((had_nginx)) && echo 'keep existing' || echo install)"; kv Extras "upgrade=$upg swap=$swap tuning=$tune monitoring=$mon rclone=$rcl"
  note 'Package installs and new accounts are not rolled back. The SSH and firewall change is.'; confirm 'Go ahead?' || die 'Cancelled. Nothing was changed.'
  self_install; dir=$VAR/setup/$(date +%Y%m%d-%H%M%S); mkdir -p "$dir"
  phase 'Packages and system basics'; if [[ -n $aptm ]]; then apt_mirror_set "$aptm"; else apt_refresh; fi; if ((upg)); then run 'Upgrade packages' apt_do upgrade -y; fi
  run 'Install utilities' apt_do install -y "${BASE_PKGS[@]}" || die 'Packages could not be installed. SSH and the firewall are untouched. Run setup again when the package server responds; finished steps are skipped or repeated safely.'; run "Set timezone to $tz" timedatectl set-timezone "$tz"; if [[ -n $newhost ]]; then change_begin "hostname: $newhost"; set_hostname "$newhost"; fi
  phase 'Admin account and key'; change_begin "SSH keys for $USERNAME"; u=1; if id "$USERNAME" >/dev/null 2>&1; then note "$USERNAME already exists."; if [[ $(passwd -S "$USERNAME" | awk '{print $2}') == P ]]; then u=0; fi; else user_create "$USERNAME"; fi; usermod -aG sudo "$USERNAME"
  if [[ -n $key ]]; then key_add "$USERNAME" "$key"; fi; if ((u)); then say "  Choose a strong password for $USERNAME (sudo asks for it):"; until passwd "$USERNAME"; do warn 'Try again.'; done; fi; ssh_require_login "$USERNAME"
  phase 'SSH and firewall'; ssh_load; for u in 80/HTTP 443/HTTPS; do run "Allow ${u#*/}" ufw allow "${u%/*}/tcp" comment "${u#*/}"; done; if ! ufw_active; then fw_offer_listeners; fi
  if [[ $SSH_PORTS == "$port" && $SSH_PASS == no && $SSH_ROOT == no && $(tr ' ' '\n' <<< "$SSH_ALLOW" | sort | xargs) == "$(tr ' ' '\n' <<< "$users" | sort | xargs)" ]] && ufw_active; then ok 'SSH already matches; nothing to change.'; else UFW_SETUP=1; ssh_tx "$port" "$(ssh_hardened_body no "$users")" "$USERNAME"; UFW_SETUP=0; fi
  phase 'Fail2Ban and automatic security updates'; f2b_install; change_begin 'automatic security updates on'; auto_updates_on
  phase 'Docker'; PULL_OK=1; BIND_OK=1
  if ((had_docker)); then note 'Kept as it is. Optional: guru docker defaults, guru docker loopback'; else
    docker_install "$src"; filter="$DF_DEFAULTS | $DF_LOOPBACK"; args=(--argjson live "$live"); if [[ -n $mirror ]]; then filter+=" | $DF_MIRROR"; args+=(--arg m "$mirror"); fi; docker_config 'logging, loopback ports and mirror' "$filter" "${args[@]}"
    if ((dgroup)); then run "Give $USERNAME Docker access" usermod -aG docker "$USERNAME"; run 'Check Docker access' runuser -u "$USERNAME" -- docker ps; fi; docker_selftest; warn 'Ports published on 0.0.0.0 bypass the firewall. Keep apps on 127.0.0.1 behind Nginx.'
  fi
  phase 'Nginx and HTTPS'; if ((had_nginx)); then note 'Existing sites kept.'; ensure_pkg certbot python3-certbot-nginx; else nginx_install; fi; if probe https://acme-v02.api.letsencrypt.org/directory; then ok "Let's Encrypt is reachable."; else issues=1; warn "Let's Encrypt is unreachable from here; certificates will have to wait."; fi
  phase 'Extras'; if ((rcl)); then ensure_pkg rclone; note 'Connect storage later: sudo rclone config, then guru backup remote NAME:PATH'; fi; if ((swap)); then YES=1 cmd_swap set 2G; fi; if ((tune)); then YES=1 cmd_tune apply; fi; if ((mon)); then cmd_monitor enable; fi; if ((!rcl && !swap && !tune && !mon)); then note 'None selected.'; fi
  phase 'Final check'; if ! cmd_audit > "$dir/audit.txt"; then issues=1; fi; DIED=0; cat "$dir/audit.txt"; if ((!PULL_OK || !BIND_OK)); then issues=1; fi
  ssh_client_config "$alias_" "$host" "$USERNAME" "$port" > "$dir/ssh-config.txt"; heading "Add this to ~/.ssh/config on your own computer (adjust IdentityFile)"; cat "$dir/ssh-config.txt"; note "Saved in $dir"
  if [[ -f /run/reboot-required ]]; then warn 'Ubuntu wants a reboot to finish updating.'; fi
  if ((issues)); then warn 'Setup finished, but some checks need your attention. See the list above.'; else ok 'Setup complete.'; fi; note 'From now on, just run: sudo guru'
  if confirm 'Reboot now?'; then systemctl reboot; fi; if ((issues)); then DIED=1; return 2; fi
}

# ─────────────────────────────── 16. Menu ─────────────────────────────

menu_items(){
  case $1 in
    main) ITEMS=('Live dashboard|dashboard' 'Check security and health|audit' 'Fix problems one by one|audit --fix' 'Set up this server|setup' 'SSH access|>ssh' 'Users|>user' 'Firewall and bans|>firewall' 'Docker|>docker' 'Websites and HTTPS|>web' 'Backups|>backup' 'Monitoring and alerts|>monitor' 'System|>system' 'History and undo|>history') ;;
    ssh) ITEMS=('Show SSH status|ssh status' 'Change the port|ssh port' 'Turn off passwords and root login|ssh harden' 'List keys|ssh keys' 'Add a key|ssh add-key' 'Remove a key|ssh remove-key' 'Allow a user|ssh allow' 'Stop allowing a user|ssh disallow' 'Sessions and recent logins|ssh sessions' 'Config for my computer|ssh client-config') ;;
    user) ITEMS=('List users|user list' 'Add an admin|user add --sudo' 'Change a password|user passwd' 'Lock a user|user lock' 'Unlock a user|user unlock' 'Delete a user|user delete') ;;
    firewall) ITEMS=('Show rules and open ports|firewall status' 'Turn on safely|firewall enable' 'Allow a port|firewall allow' 'Delete a rule|firewall delete' 'Turn off|firewall disable' 'Fail2Ban status|fail2ban status' 'Install or repair Fail2Ban|fail2ban install' 'Ban an address|fail2ban ban' 'Unban an address|fail2ban unban' 'Never ban an address|fail2ban trust' 'Tune limits|fail2ban tune') ;;
    docker) ITEMS=('Status|docker status' 'Install|docker install' 'Container logs|docker logs' 'Restart a container|docker restart' 'Stop a container|docker stop' 'Compose projects|docker stacks' 'Update a Compose project|docker update' 'Publicly exposed containers|docker exposed' 'Limit logs and keep containers on restart|docker defaults' 'Publish on localhost by default|docker loopback' 'Registry mirror|docker mirror' 'Free disk space|docker prune' 'Self-test|docker test') ;;
    web) ITEMS=('Nginx status and sites|nginx status' 'Install Nginx and Certbot|nginx install' 'Add a site|nginx add' 'Enable a site|nginx enable' 'Disable a site|nginx disable' 'Remove a site|nginx remove' 'Certificates|ssl list' 'Issue a certificate|ssl issue' 'Test renewal|ssl renew --test' 'Traffic summary|nginx top' 'Error log|nginx logs error') ;;
    backup) ITEMS=('List backups|backup list' 'Back up now|backup create' 'Verify the latest|backup verify latest' 'Restore to a side folder|backup restore latest' 'Daily schedule|backup schedule' 'Show paths|backup paths' 'Add a path|backup add-path' 'Remove a path|backup remove-path' 'Off-site copy (rclone)|backup remote') ;;
    monitor) ITEMS=('Status|monitor status' 'Last 24 hours|monitor history 24' 'Last 7 days|monitor history 168' 'Start recording|monitor enable' 'Stop recording|monitor disable' 'Telegram alerts|monitor telegram' 'Webhook alerts|monitor webhook' 'Send a test alert|monitor test' 'Watch a URL|monitor watch' 'All settings|config list') ;;
    system) ITEMS=('Overview|status' 'Install updates|system upgrade' 'Turn on automatic updates|system auto-updates on' 'Services|service list' 'Restart a service|service restart' 'Service logs|service logs' 'Recent errors|logs errors' 'Swap|swap status' 'Create or resize swap|swap set' 'Kernel tuning status|tune status' 'Apply kernel tuning|tune apply' 'Hostname|system hostname' 'Timezone|system timezone' 'Package mirror|system apt-mirror' 'Free disk space|system clean' 'Reboot|system reboot') ;;
    history) ITEMS=('List changes|history --files' 'Undo the latest change|undo') ;;
  esac
}
menu(){ # NAME TITLE
  local name=$1 title=$2 sel=0 top=0 i n out status label cmd rc args room; menu_items "$name"; tui_on
  while :; do
    menu_items "$name"; n=${#ITEMS[@]}; term_size; read_mem; read_disk; read_load; status="$(hostname) $S_DOT load $LOAD1 $S_DOT memory $MEM_PCT% $S_DOT disk $DISK_PCT%"
    room=$((ROWS-7)); ((room<3)) && room=3; ((sel<top)) && top=$sel; ((sel>=top+room)) && top=$((sel-room+1)); ((n<=room)) && top=0
    out=$'\e[H'" ${B}Server Guru$N ${D}$GURU_VERSION$N"$'\e[K\n'" $D$status$N"$'\e[K\n\e[K\n'" $B$title$N"$'\e[K\n'
    for ((i=top;i<n && i<top+room;i++)); do label=${ITEMS[i]%%|*}; cmd=${ITEMS[i]#*|}; if [[ $cmd == '>'* ]]; then cmd=$S_PTR; else cmd="guru $cmd"; fi; pad "$label" 44; if ((i==sel)); then out+=" $INV $S_PTR $OUT$N $A$cmd$N"; else out+="    $OUT $D$cmd$N"; fi; out+=$'\e[K\n'; done
    out+=$'\e[J\n'" ${B}${S_UP} ${S_DOWN}$N move  ${B}Enter$N open  ${B}q$N $([[ $name == main ]] && echo quit || echo back)"; printf '%s' "$out"
    read_key 5 || continue
    case $KEY in up|k) sel=$(((sel+n-1)%n));; down|j) sel=$(((sel+1)%n));; [1-9]) if ((KEY<=n)); then sel=$((KEY-1)); fi;; q|esc|left) tui_off; return 0;;
      enter|right) cmd=${ITEMS[sel]#*|}; tui_off
        if [[ $cmd == '>'* ]]; then menu "${cmd#>}" "${ITEMS[sel]%%|*}"; else read -ra args <<< "$cmd"; rc=0; printf '%s$ guru %s%s\n' "$D" "$cmd" "$N"; trap : INT; "$BASH" "$SELF" "${args[@]}" || rc=$?; trap 'exit 130' INT; if [[ $cmd != dashboard || $rc != 0 ]]; then printf '\n  %sPress any key to return%s' "$D" "$N"; IFS= read -rsn1 _ || exit 0; printf '\n'; fi; fi; tui_on ;;
    esac
  done
}

# ────────────────────────────── 17. Entry ─────────────────────────────

COMMANDS=(setup dashboard status audit ssh user firewall fail2ban docker nginx ssl backup monitor system service swap tune logs config history undo install uninstall help version)
self_install(){
  if ((DRY)); then note "[dry-run] install $BIN"; return 0; fi
  if [[ $SELF != "$BIN" ]] && ! cmp -s "$SELF" "$BIN"; then install -m 755 "$SELF" "$BIN.new"; mv -f "$BIN.new" "$BIN"; ok "Installed as $BIN"; fi
  if [[ -d /etc/bash_completion.d ]]; then printf '# Server Guru\n_guru(){ local c=${COMP_WORDS[COMP_CWORD]}; if ((COMP_CWORD==1)); then COMPREPLY=($(compgen -W "%s" -- "$c")); fi; }\ncomplete -o default -F _guru guru\n' "${COMMANDS[*]}" > /etc/bash_completion.d/guru; chmod 644 /etc/bash_completion.d/guru; fi
}
cmd_uninstall(){
  confirm 'Remove the guru command and its timers? Server configuration, backups and history stay.' || die 'Cancelled.'; need_lock; local t
  for t in monitor backup; do if unit_exists "server-guru-$t.timer"; then run "Stop $t timer" systemctl disable --now "server-guru-$t.timer"; fi; mut rm -f "/etc/systemd/system/server-guru-$t.timer" "/etc/systemd/system/server-guru-$t.service"; done
  mut systemctl daemon-reload; mut rm -f /usr/local/sbin/guru /etc/bash_completion.d/guru; ok 'Removed.'; note "Kept: $ETC, $VAR (includes backups), /var/log/server-guru.log"
}
cmd_help(){
  cat <<HELP
${B}Server Guru $GURU_VERSION${N}: set up, change and watch an Ubuntu VPS

  guru                     Menu with everything below
  guru setup               Guided setup for a new server, or to bring an existing one in line
  guru dashboard           Live monitor (--once for a snapshot, --interval N)
  guru status              Summary (--json for scripts)
  guru audit               Security and health score (--fix walks through repairs, --json)

${B}Access${N}
  guru ssh                 status harden port allow disallow keys add-key remove-key sessions client-config
  guru user                list add delete passwd lock unlock sudo docker
  guru firewall            status enable disable allow deny limit delete
  guru fail2ban            status install ban unban trust tune
${B}Services${N}
  guru docker              install status logs start stop restart stacks update prune mirror defaults loopback exposed test
  guru nginx               install status sites add enable disable remove test reload logs top
  guru ssl                 list issue renew delete
  guru service             list status start stop restart reload enable disable logs
${B}Care${N}
  guru backup              create list verify contents restore schedule paths add-path remove-path remote
  guru monitor             status enable disable history telegram webhook test watch unwatch
  guru system              info update upgrade auto-updates hostname timezone apt-mirror clean reboot
  guru swap | tune         status set remove | status apply remove
  guru logs                errors auth guru
  guru config              list set unset
  guru history | undo      Recorded file changes, and how to reverse them
  guru install | uninstall The guru command itself

${B}Options${N}  --yes accept prompts   --dry-run show changes only   --force accept destructive prompts
         --json machine output  --no-color
Run a command with a wrong argument to see its full usage.
HELP
}
main(){
  local args=() a cmd
  if ((BASH_VERSINFO[0]<5)); then
    case ${1:-} in --version|version) echo "$GURU_VERSION"; exit 0;; esac
    echo 'Server Guru runs on the Ubuntu server, not on this computer (it needs Bash 5). Copy it over: scp server-guru.sh root@SERVER:' >&2; exit 1
  fi
  while (($#)); do case $1 in --yes|-y) YES=1;; --dry-run) DRY=1;; --force) FORCE=1;; --json) JSON=1;; --no-color) NO_COLOR=1;; --) shift; args+=("$@"); break;; *) args+=("$1");; esac; shift; done
  ui_init; set -- "${args[@]}"; cmd=${1:-menu}; (($#)) && shift
  case $cmd in help|--help|-h) cmd_help; exit 0;; version|--version|-V) echo "$GURU_VERSION"; exit 0;; --audit) cmd=audit;; esac
  if [[ $cmd != menu && " ${COMMANDS[*]} " != *" $cmd "* ]]; then usage_die "Unknown command: $cmd. Try: guru help"; fi
  if ((EUID)); then
    if have sudo && [[ -t 0 ]]; then a=(); ((YES)) && a+=(--yes); ((DRY)) && a+=(--dry-run); ((FORCE)) && a+=(--force); ((JSON)) && a+=(--json); [[ -n ${NO_COLOR:-} ]] && a+=(--no-color); [[ $cmd == menu ]] || a+=("$cmd"); exec sudo -- "$BASH" "$SELF" "${a[@]}" "$@"; fi
    die 'Run as root: sudo guru'
  fi
  [[ -r /etc/os-release ]] || die 'This is not a supported Linux server.'; need_systemd
  LOG=/var/log/server-guru.log; touch "$LOG"; chmod 600 "$LOG"; install -d -m 700 "$VAR"; shopt -s nullglob
  trap cleanup EXIT; trap 'LAST_ERR="line $LINENO: $BASH_COMMAND"; log "FAILED $LAST_ERR"' ERR; trap 'exit 130' INT; trap 'exit 143' TERM HUP
  tmpd
  case $cmd in menu) interactive || { cmd_help; exit 0; }; menu main 'What do you want to do?';; install) need_lock; self_install; ok 'Run: sudo guru';; *) "cmd_$cmd" "$@";; esac
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
