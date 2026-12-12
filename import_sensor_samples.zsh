#!/bin/zsh
# =============================================================================
# import_sensor_samples.zsh - Workspace ONE UEM sensor importer for macOS (no PowerShell needed)
#
# A zsh port of import_sensor_samples.ps1 from
#   https://github.com/euc-oss/euc-samples/tree/main/UEM-Samples/Sensors
# Original authors/contributors: Josue Negron, Chris Halstead, Phil Helmling (VMware / Omnissa).
# Original licence: BSD-3-Clause. This port is a derivative work: keep the upstream LICENSE and
# copyright notice with any redistribution.
#
# Uses only tools shipped with macOS: zsh, curl, plutil, base64, grep, tr, mktemp.
#
# What it does (same REST calls as the original):
#   import   parse sensor scripts in a folder, create them in a UEM organization group
#   update   --update overwrites sensors that already exist (matched by name)
#   assign   --sg-name / --sg-id assigns imported or updated sensors to a smart group
#   export   --export downloads every sensor in the organization group as a script file
#   delete   --delete removes ALL sensors in the organization group (destructive)
#
# Differences from the PowerShell original (deliberate):
#   * OAuth 2.0 client credentials (preferred): --client-id plus a secret from $WS1_CLIENT_SECRET or a
#     hidden prompt, exchanged at the region's token URL for a bearer token (refreshed once on 401).
#     Legacy Basic auth (--admin / $WS1_ADMIN_PASSWORD) is still available.
#   * Secrets are never taken from command-line arguments (visible to other users via ps). curl gets
#     credentials from a mode-600 temp file that is deleted on exit.
#   * --dry-run: reads from UEM (to see what exists) but writes nothing.
#   * Confirmation before any write unless --yes. Delete always requires typing the OG name.
#   * Metadata check is "required keys present" (Description, Execution Context, Return Type). The
#     original's check is inverted in a way that skips files containing every key; this port does not.
#   * Smart-group assignment is skipped if ANY existing assignment matches (the original only
#     looked at the last one), and EVENT triggers work as documented (the original always
#     treated the trigger type as EVENT).
#   * The folder to scan is --dir (default: current directory); the original ignored its own
#     -SensorsDirectory parameter. Only regular, non-hidden files are considered.
#   * "Variables:" metadata is parsed by neither side into the API body, so it is ignored here too.
#   * Sensor names from UEM are sanitised before being used as file names on export.
#   * https is required except for localhost (used by the test mock).
#
# Usage: zsh import_sensor_samples.zsh --server https://asXXX.awmdm.com --admin <user> \
#          --api-key <tenant code> (--org-name <name> | --org-id <id>) [options]
#        zsh import_sensor_samples.zsh --help
# =============================================================================
emulate -L zsh
setopt no_nomatch null_glob
unsetopt xtrace verbose 2>/dev/null
PATH="/usr/bin:/bin:/usr/sbin:/sbin"

SCRIPT_NAME="${0:t}"

usage() {
  cat <<EOF
Usage: zsh $SCRIPT_NAME --server URL --client-id ID (--region R | --token-url URL) (--org-name NAME | --org-id ID) [options]

Required (or set the environment variable):
  --server URL        UEM API server, e.g. https://as123.awmdm.com (no /API)       [WS1_SERVER]
  --org-name NAME     Organization group name (searched; you pick if several match)
  --org-id ID         Organization group numeric ID (alternative to --org-name)

OAuth 2.0 (recommended; SaaS only; create the client in UEM: Groups & Settings > Configurations >
OAuth Client Management, with a role that allows the sensor and system-group REST APIs):
  --client-id ID      OAuth client ID                                              [WS1_CLIENT_ID]
  --region R          na | emea | apac | uat  -> https://R.uemauth.workspaceone.com/connect/token
  --token-url URL     ...or the full token URL                                     [WS1_TOKEN_URL]
  Client secret: set WS1_CLIENT_SECRET, or you will be prompted (hidden). There is no secret flag.
  --api-key KEY       Optional aw-tenant-code header (sent only if given)           [WS1_API_KEY]

Legacy Basic auth (used only when no --client-id is given):
  --admin USER        UEM admin with API role                                      [WS1_ADMIN]
  --api-key KEY       REST API key (aw-tenant-code), required for Basic auth       [WS1_API_KEY]
  Password: set WS1_ADMIN_PASSWORD, or you will be prompted (hidden). There is no --password flag.

Options:
  --dir PATH          Folder of sensor scripts (default: current directory)
  --sg-name NAME      Assign imported/updated sensors to this smart group
  --sg-id ID          ...or by smart group numeric ID
  --update            Overwrite existing sensors of the same name
  --platform P        Only handle macOS | Windows | Linux sensors
  --trigger-type T    SCHEDULE (default) | EVENT | SCHEDULEANDEVENT
  --login --logout --startup --user-switch    Event triggers (with EVENT/SCHEDULEANDEVENT)
  --assign-only       Do not create/update; only assign sensors that ALREADY exist to --sg-name/--sg-id
  --tiers LIST        Only handle sensors in these tiers, e.g. core,extended (tiers come from the
                      manifest CSV: core, extended, heavy, optional-privacy-review)
  --manifest PATH     Manifest CSV for --tiers (default: sensors-manifest.csv next to tools/)
  --set-triggers      Change the trigger of EXISTING assignments (needs --sg-name/--sg-id): sets exactly the
                      trigger type and events you pass; other smart groups in that assignment group are kept
  --network-change    Event trigger: network change (with EVENT/SCHEDULEANDEVENT)
  --show-assignments NAME   Read-only: print the raw assignment record UEM holds for one sensor (by name)
  --dry-run           Show what would happen; make no changes in UEM
  --yes               Do not ask for confirmation before creating/updating/assigning
  --export            Download all sensors of the organization group as script files
  --export-dir PATH   Folder for --export (default: current directory)
  --delete            DELETE ALL sensors in the organization group (asks you to type the OG name)
  --help              This text

Sensor files need these metadata comments (see README in the euc-samples Sensors folder):
  # Description: ...   # Execution Context: SYSTEM|USER   # Return Type: INTEGER|BOOLEAN|STRING|DATETIME
EOF
}

# ---------------------------------------------------------------- output helpers
if [[ -t 1 ]]; then C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_0=$'\e[0m'; else C_G=""; C_Y=""; C_R=""; C_0=""; fi
info() { print -r -- "$*"; }
good() { print -r -- "${C_G}$*${C_0}"; }
warn() { print -r -- "${C_Y}$*${C_0}" >&2; }
bad()  { print -r -- "${C_R}$*${C_0}" >&2; }
die()  { bad "ERROR: $*"; exit 1; }
interactive() { [[ -t 0 && -t 1 ]]; }
confirm() { # confirm "question" -> 0 if yes
  local a; read -r "a?$1 [y/N] " || return 1; [[ "$a" == [yY] || "$a" == [yY][eE][sS] ]]
}

# ---------------------------------------------------------------- arguments
SERVER="${WS1_SERVER:-}"; ADMIN="${WS1_ADMIN:-}"; API_KEY="${WS1_API_KEY:-}"; PASSWORD="${WS1_ADMIN_PASSWORD:-}"
CLIENT_ID="${WS1_CLIENT_ID:-}"; CLIENT_SECRET="${WS1_CLIENT_SECRET:-}"; TOKEN_URL="${WS1_TOKEN_URL:-}"; REGION=""
ORG_NAME=""; ORG_ID=""; DIR="."; SG_NAME=""; SG_ID=""; DO_UPDATE=0; DO_DELETE=0; DO_EXPORT=0; EXPORT_DIR=""
SHOW_ASSIGN=""; SET_TRIG=0; EV_NET=0; ASSIGN_ONLY=0; TIERS=""; MANIFEST="${0:A:h}/../sensors-manifest.csv"
PLATFORM_ARG=""; TRIGGER="SCHEDULE"; EV_LOGIN=0; EV_LOGOUT=0; EV_STARTUP=0; EV_USERSWITCH=0; DRY=0; YES=0
while (( $# )); do
  case "$1" in
    --server) SERVER="${2:-}"; shift 2 ;;     --admin) ADMIN="${2:-}"; shift 2 ;;
    --api-key) API_KEY="${2:-}"; shift 2 ;;
    --client-id) CLIENT_ID="${2:-}"; shift 2 ;;  --token-url) TOKEN_URL="${2:-}"; shift 2 ;;
    --region) REGION="${(L)2:-}"; shift 2 ;;
    --client-secret) die "There is no secret flag (it would be visible in ps). Set WS1_CLIENT_SECRET or use the prompt." ;;   --org-name) ORG_NAME="${2:-}"; shift 2 ;;
    --org-id) ORG_ID="${2:-}"; shift 2 ;;     --dir) DIR="${2:-}"; shift 2 ;;
    --sg-name) SG_NAME="${2:-}"; shift 2 ;;   --sg-id) SG_ID="${2:-}"; shift 2 ;;
    --platform) PLATFORM_ARG="${2:-}"; shift 2 ;;
    --trigger-type) TRIGGER="${(U)2:-}"; shift 2 ;;
    --export-dir) EXPORT_DIR="${2:-}"; shift 2 ;;
    --update) DO_UPDATE=1; shift ;;  --delete) DO_DELETE=1; shift ;;  --export) DO_EXPORT=1; shift ;;
    --login) EV_LOGIN=1; shift ;;    --logout) EV_LOGOUT=1; shift ;;
    --startup) EV_STARTUP=1; shift ;; --user-switch) EV_USERSWITCH=1; shift ;;
    --assign-only) ASSIGN_ONLY=1; shift ;;
    --show-assignments) SHOW_ASSIGN="${(L)2:-}"; shift 2 ;;
    --set-triggers) SET_TRIG=1; shift ;;     --network-change) EV_NET=1; shift ;;
    --tiers) TIERS="${(L)2:-}"; shift 2 ;;     --manifest) MANIFEST="${2:-}"; shift 2 ;;
    --dry-run) DRY=1; shift ;;       --yes) YES=1; shift ;;
    --help|-h) usage; exit 0 ;;
    --password|-p) die "There is no password flag (it would be visible in ps). Set WS1_ADMIN_PASSWORD or use the prompt." ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done

[[ -n "$SERVER" ]]  || die "--server is required"
if [[ -n "$CLIENT_ID" ]]; then
  AUTH_MODE="oauth"
  if [[ -z "$TOKEN_URL" ]]; then
    case "$REGION" in
      na|emea|apac|uat) TOKEN_URL="https://$REGION.uemauth.workspaceone.com/connect/token" ;;
      "") die "OAuth needs --region (na|emea|apac|uat) or --token-url" ;;
      *) die "--region must be na, emea, apac or uat" ;;
    esac
  fi
  [[ "$TOKEN_URL" == https://* || "$TOKEN_URL" == (http://127.0.0.1|http://127.0.0.1:*|http://localhost|http://localhost:*)* ]] \
    || die "Refusing non-https token URL (the client secret would be sent in clear text)."
  [[ "$CLIENT_ID" != *[\"$'\n':]* ]] || die "client ID contains unsupported characters"
else
  AUTH_MODE="basic"
  [[ -n "$ADMIN" ]]   || die "Provide --client-id (OAuth, recommended) or --admin (Basic auth)"
  [[ -n "$API_KEY" ]] || die "--api-key is required for Basic auth"
fi
[[ -n "$ORG_NAME" || -n "$ORG_ID" ]] || die "Provide --org-name or --org-id"
[[ -z "$ORG_ID" || "$ORG_ID" == <-> ]] || die "--org-id must be numeric"
[[ -z "$SG_ID" || "$SG_ID" == <-> ]] || die "--sg-id must be numeric"
[[ "$TRIGGER" == (SCHEDULE|EVENT|SCHEDULEANDEVENT) ]] || die "--trigger-type must be SCHEDULE, EVENT or SCHEDULEANDEVENT"
(( DO_DELETE + DO_EXPORT <= 1 )) || die "Use only one of --delete and --export"
(( ! SET_TRIG )) || ASSIGN_ONLY=1
(( ! ASSIGN_ONLY )) || [[ -n "$SG_NAME$SG_ID" ]] || die "--assign-only/--set-triggers need --sg-name or --sg-id"
if (( SET_TRIG )) && [[ "$TRIGGER" != SCHEDULE ]] && (( ! (EV_LOGIN + EV_LOGOUT + EV_STARTUP + EV_USERSWITCH + EV_NET) )); then
  die "--trigger-type $TRIGGER needs at least one event flag (--login --logout --startup --user-switch --network-change)"
fi
typeset -A TIER_OF
if [[ -n "$TIERS" ]]; then
  [[ -r "$MANIFEST" ]] || die "Manifest not found: $MANIFEST (use --manifest PATH)"
  { local _l _n _t; while IFS=, read -r _n _ _t _; do [[ "$_n" == name ]] && continue; TIER_OF[${(L)_n}]="${(L)_t}"; done < "$MANIFEST"; }
  (( $#TIER_OF )) || die "Manifest has no usable rows: $MANIFEST"
fi
[[ "$API_KEY$ADMIN" != *[\"$'\n']* ]] || die "admin/api-key contain unsupported characters"

# --platform -> internal os code
PLATFORM_OS=""
if [[ -n "$PLATFORM_ARG" ]]; then
  case "${(L)PLATFORM_ARG}" in
    macos) PLATFORM_OS="APPLE_OSX" ;; windows) PLATFORM_OS="WIN_RT" ;; linux) PLATFORM_OS="LINUX" ;;
    *) die "--platform must be macOS, Windows or Linux" ;;
  esac
fi

# server URL: strip trailing slashes and /API; https required except localhost
SERVER="${SERVER%%/}"; SERVER="${SERVER%/API}"; SERVER="${SERVER%%/}"
[[ "$SERVER" == http*://* ]] || SERVER="https://$SERVER"
if [[ "$SERVER" != https://* && "$SERVER" != (http://127.0.0.1|http://127.0.0.1:*|http://localhost|http://localhost:*) ]]; then
  die "Refusing non-https server (credentials would be sent in clear text)."
fi
BASE="$SERVER/API"

# ---------------------------------------------------------------- temp dir + credentials
umask 077
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ws1imp.XXXXXX") || die "cannot create temp dir"
trap 'rm -rf "$WORK"' EXIT
trap 'rm -rf "$WORK"; exit 130' INT TERM
RESP="$WORK/resp.json"; BODY="$WORK/body.json"

cfg_esc() { local v="$1"; v="${v//\\/\\\\}"; v="${v//\"/\\\"}"; print -rn -- "$v"; }   # escape for a curl config quoted value
write_auth_cfg() { # write_auth_cfg <authorization header value>
  { print -r -- "header = \"Authorization: $1\""
    [[ -n "$API_KEY" ]] && print -r -- "header = \"aw-tenant-code: $(cfg_esc "$API_KEY")\""
  } > "$WORK/auth.cfg"
}
get_token() { # exchange client credentials for a bearer token (also used to refresh)
  local code tok
  { print -r -- "user = \"$(cfg_esc "$CLIENT_ID"):$(cfg_esc "$CLIENT_SECRET")\""; } > "$WORK/tokauth.cfg"
  code=$(curl -sS --max-time 60 -K "$WORK/tokauth.cfg" -X POST -H "Content-Type: application/x-www-form-urlencoded" \
         --data "grant_type=client_credentials" -o "$WORK/tok.json" -w '%{http_code}' "$TOKEN_URL" 2>"$WORK/curl.err") \
    || { bad "Token request failed: $(head -c 300 "$WORK/curl.err")"; return 1; }
  if [[ "$code" != 2?? ]]; then bad "Token endpoint returned HTTP $code (check client ID/secret, region and that the client is Enabled)"; return 1; fi
  tok=$(plutil -extract access_token raw -o - "$WORK/tok.json" 2>/dev/null)
  [[ -n "$tok" && "$tok" != *[\"$'\n']* ]] || { bad "Token response had no usable access_token"; return 1; }
  write_auth_cfg "Bearer $tok"
  return 0
}

if [[ "$AUTH_MODE" == oauth ]]; then
  if [[ -z "$CLIENT_SECRET" ]]; then
    interactive || die "No client secret: set WS1_CLIENT_SECRET for non-interactive use."
    read -rs "CLIENT_SECRET?OAuth client secret for $CLIENT_ID: "; print
  fi
  [[ -n "$CLIENT_SECRET" ]] || die "Empty client secret"
  info "Requesting OAuth token from $TOKEN_URL"
  get_token || die "Could not obtain an OAuth token"
  good "OAuth token obtained"
else
  if [[ -z "$PASSWORD" ]]; then
    interactive || die "No password: set WS1_ADMIN_PASSWORD for non-interactive use."
    read -rs "PASSWORD?Password for $ADMIN: "; print
  fi
  [[ -n "$PASSWORD" ]] || die "Empty password"
  AUTH_B64=$(printf '%s:%s' "$ADMIN" "$PASSWORD" | base64 | tr -d '\n')
  unset PASSWORD
  write_auth_cfg "Basic $AUTH_B64"
  unset AUTH_B64
fi

# ---------------------------------------------------------------- helpers
jesc() { local s="$1"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\t'/\\t}"; s="${s//$'\r'/}"; s="${s//$'\n'/\\n}"; print -rn -- "$s"; }
urlenc() { local LC_ALL=C s="$1" o="" c i; for (( i=1; i<=${#s}; i++ )); do c="${s[i]}"
  case "$c" in [a-zA-Z0-9.~_-]) o+="$c" ;; *) o+=$(printf '%%%02X' "'$c") ;; esac; done; print -rn -- "$o"; }
jget() { plutil -extract "$1" raw -o - "$RESP" 2>/dev/null; }     # value at key path in last response
jid()  { local v; v=$(jget "$1.Value"); [[ -n "$v" ]] || v=$(jget "$1"); print -rn -- "$v"; }  # Id may be {Value:n} or n

# api METHOD PATH VERSION [bodyfile]   VERSION: 1 -> application/json, 2 -> application/json;version=2
API_STATUS=""
api() {
  local method="$1" ep="$2" ver="$3" bodyf="${4:-}" accept="application/json" code
  [[ "$ver" == 2 ]] && accept="application/json;version=2"
  local -a args; args=(-sS --max-time 90 -K "$WORK/auth.cfg" -H "Accept: $accept" -H "Content-Type: application/json" -X "$method" -o "$RESP" -w '%{http_code}')
  [[ -n "$bodyf" ]] && args+=(--data-binary "@$bodyf")
  : > "$RESP"
  code=$(curl "${args[@]}" "$BASE$ep" 2>"$WORK/curl.err") || { API_STATUS="curl"; bad "curl failed: $(head -c 300 "$WORK/curl.err")"; return 1; }
  API_STATUS="$code"
  if [[ "$code" == 401 && "$AUTH_MODE" == oauth && "${API_RETRIED:-0}" == 0 ]]; then
    warn "HTTP 401: refreshing OAuth token and retrying once"
    API_RETRIED=1; get_token && { api "$method" "$ep" "$ver" "$bodyf"; local rc=$?; API_RETRIED=0; return $rc; }
    API_RETRIED=0
  fi
  if [[ "$code" != 2?? ]]; then
    [[ "${API_QUIET:-0}" == 1 ]] || bad "HTTP $code from $method $ep: $(head -c 300 "$RESP" | tr '\n' ' ')"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------- organization group
OG_NAME=""; OG_ID=""; OG_UUID=""
choose() { # choose COUNT -> sets CHOICE (0-based); prompts if COUNT>1
  local n="$1" a
  CHOICE=0; (( n > 1 )) || return 0
  interactive || die "Multiple matches found; run interactively or use the numeric --org-id/--sg-id."
  while true; do
    read -r "a?Type the number of your choice, or Q to quit: "
    [[ "$a" == [qQ] ]] && exit 0
    [[ "$a" == <-> && "$a" -lt $n ]] && { CHOICE="$a"; return 0; }
    warn "  [$a] is not a valid selection."
  done
}
resolve_org() {
  if [[ -n "$ORG_NAME" ]]; then
    info "Getting Organization ID from group name"
    api GET "/system/groups/search?name=$(urlenc "$ORG_NAME")" 2 || die "Organization group search failed"
    local total i; total=$(jget TotalResults); [[ "$total" == <-> ]] || total=0
    (( total > 0 )) || die "Group name '$ORG_NAME' not found"
    if (( total > 1 )); then
      warn $'\nMultiple OGs found:'
      for (( i=0; i<total; i++ )); do info "  $i: $(jget OrganizationGroups.$i.Name)   id=$(jid OrganizationGroups.$i.Id)   $(jget OrganizationGroups.$i.Country)"; done
    fi
    choose "$total"; i="$CHOICE"
    OG_NAME=$(jget OrganizationGroups.$i.Name); OG_ID=$(jid OrganizationGroups.$i.Id); OG_UUID=$(jget OrganizationGroups.$i.Uuid)
  else
    info "Getting Organization from group ID"
    api GET "/system/groups/$ORG_ID" 2 || die "Organization group lookup failed"
    OG_ID=$(jid Id); OG_NAME=$(jget Name); OG_UUID=$(jget Uuid)
    [[ "$OG_ID" == "$ORG_ID" ]] || die "Group ID $ORG_ID not found"
  fi
  [[ -n "$OG_UUID" && -n "$OG_ID" ]] || die "Could not read the organization group ID/UUID from the response"
  good "Organization '$OG_NAME': id=$OG_ID uuid=$OG_UUID"
}

SG_UUID=""
resolve_sg() {
  [[ -n "$SG_ID$SG_NAME" ]] || return 0
  if [[ -n "$SG_ID" ]]; then
    api GET "/mdm/smartgroups/$SG_ID" 1 || die "Smart group lookup failed"
    [[ "$(jget SmartGroupID)" == "$SG_ID" ]] || die "Smart group ID $SG_ID not found"
    SG_UUID=$(jget SmartGroupUuid); SG_NAME=$(jget Name)
  else
    api GET "/mdm/smartgroups/search?name=$(urlenc "$SG_NAME")&managedbyorganizationgroupid=$OG_ID" 1 || die "Smart group search failed"
    local total i; total=$(jget Total); [[ "$total" == <-> ]] || total=0
    (( total > 0 )) || die "Smart group '$SG_NAME' not found under OG $OG_ID"
    if (( total > 1 )); then
      warn $'\nMultiple smart groups found:'
      for (( i=0; i<total; i++ )); do info "  $i: $(jget SmartGroups.$i.Name)   id=$(jget SmartGroups.$i.SmartGroupID)   $(jget SmartGroups.$i.ManagedByOrganizationGroupName)"; done
    fi
    choose "$total"; i="$CHOICE"
    SG_UUID=$(jget SmartGroups.$i.SmartGroupUuid); SG_NAME=$(jget SmartGroups.$i.Name)
  fi
  [[ -n "$SG_UUID" ]] || die "Could not read smart group UUID"
  good "Smart group '$SG_NAME': uuid=$SG_UUID"
}

check_console_version() {
  info "Checking console version"
  api GET "/system/info" 1 || { warn "Could not read console version; continuing."; return 0; }
  local v digits; v=$(jget ProductVersion); digits="${v//./}"
  if [[ "$digits" == <-> && "$digits" -lt 18110 ]]; then
    warn "Console version $v is older than 18.11; sensors need 18.11.0.0 or newer."
    interactive && confirm "Continue anyway?" || die "Unsupported console version."
  else
    good "Console version ${v:-unknown}"
  fi
}

# existing sensors in the OG: EXIST_UUID[name_lower]=uuid, plus ordered arrays for delete/export
typeset -A EXIST_UUID
typeset -a EX_NAMES EX_UUIDS
load_sensors() {
  info "Getting list of sensors in the console"
  api GET "/mdm/devicesensors/list/$OG_UUID" 2 || die "Could not list sensors"
  local total n i name uuid
  total=$(jget total_results); [[ "$total" == <-> ]] || total=0
  n=$(jget result_set); [[ "$n" == <-> ]] || n=0
  (( n < total )) && warn "UEM reports $total sensors but returned $n (paged list?). Existing-sensor detection may be incomplete."
  EXIST_UUID=(); EX_NAMES=(); EX_UUIDS=()
  for (( i=0; i<n; i++ )); do
    name=$(jget result_set.$i.name); uuid=$(jget result_set.$i.uuid)
    [[ -n "$name" && -n "$uuid" ]] || continue
    EXIST_UUID[${(L)name}]="$uuid"; EX_NAMES+=("$name"); EX_UUIDS+=("$uuid")
  done
  info "$#EX_UUIDS sensors found in console"
}

# ---------------------------------------------------------------- export
b64dec() { base64 -d 2>/dev/null || base64 -D; }
do_export() {
  local dest="$EXPORT_DIR"
  if [[ -z "$dest" ]]; then
    if interactive; then read -r "dest?Folder to download sensors to (Enter = current directory): "; fi
    [[ -n "$dest" ]] || dest="."
  fi
  [[ -d "$dest" ]] || die "Export folder does not exist: $dest"
  load_sensors
  local i name uuid qt ext safe out data n=0
  for (( i=1; i<=$#EX_UUIDS; i++ )); do
    uuid="${EX_UUIDS[i]}"; name="${EX_NAMES[i]}"
    api GET "/mdm/devicesensors/$uuid" 1 || { warn "skip $name"; continue; }
    qt=$(jget query_type); data=$(jget script_data)
    [[ -n "$data" ]] || { warn "No script data for $name; skipped"; continue; }
    case "${(U)qt}" in POWERSHELL|1) ext=ps1 ;; PYTHON|2) ext=py ;; BASH|3) ext=sh ;; ZSH|4) ext=zsh ;; *) warn "Unknown query_type '$qt' for $name; skipped"; continue ;; esac
    safe="${name//[^A-Za-z0-9_.-]/_}"; safe="${safe##.}"; [[ -n "$safe" ]] || safe="sensor_$i"
    out="$dest/$safe.$ext"
    if [[ -e "$out" && $YES -ne 1 ]]; then warn "$out exists; skipped (use --yes to overwrite)"; continue; fi
    if (( DRY )); then info "[dry-run] would write $out"; else
      print -rn -- "$data" | b64dec > "$out" && { info "Exported $name -> $out"; (( n++ )); }
    fi
  done
  good "Exported $n sensor(s) to $dest"
}

# ---------------------------------------------------------------- delete
do_delete() {
  load_sensors
  (( $#EX_UUIDS )) || { info "No sensors to delete."; return 0; }
  bad $'\n'"This will DELETE ALL $#EX_UUIDS sensors in '$OG_NAME' on $SERVER, including ones not created by this tool."
  local nm; for nm in "${EX_NAMES[@]}"; do info "  - $nm"; done
  if (( DRY )); then info "[dry-run] nothing deleted."; return 0; fi
  interactive || die "Delete requires an interactive terminal."
  local a; read -r "a?Type the organization group name ($OG_NAME) to confirm: "
  [[ "$a" == "$OG_NAME" ]] || { info "Name did not match. Nothing deleted."; return 1; }
  local i
  for (( i=1; i<=$#EX_UUIDS; i++ )); do
    info "Deleting sensor ${EX_NAMES[i]}"
    printf '{"organization_group_uuid":"%s","sensor_uuids":["%s"]}' "$OG_UUID" "${EX_UUIDS[i]}" > "$BODY"
    api POST "/mdm/devicesensors/bulkdelete" 1 "$BODY" || warn "  delete failed"
  done
}

# ---------------------------------------------------------------- sensor files
EXCLUDE_RE='import_sensor_samples|get_enrollment_sid_32_64|check_matching_sid_sensor|templat'
meta() { # meta "Key" file -> last "Key: value" value, cleaned like the original (strip # " ' and edge spaces)
  local line v; line=$(tr -d '\r' < "$2" | grep -F -- "$1: " | tail -1)
  [[ -n "$line" ]] || return 1
  v="${line##*$1: }"; v="${v//[#\"\']/}"; v="${v## }"; v="${v%% }"
  while [[ "$v" == " "* ]]; do v="${v# }"; done; while [[ "$v" == *" " ]]; do v="${v% }"; done
  print -rn -- "$v"
}

typeset -A WILL            # name -> "create|update|skip"
N_TRIGGERED=0; N_ALREADY=0; N_CREATED=0; N_UPDATED=0; N_SKIPPED=0; N_FAILED=0; N_ASSIGNED=0

# parse_sensor FILE -> sets S_* ; returns 1 (with message) if the file is not a valid sensor
parse_sensor() {
  local f="$1" base lc shebang plat_meta
  base="${f:t}"; lc="${(L)base}"
  S_DESC=$(meta "Description" "$f") || { warn "$base: missing '# Description:' header; skipped"; return 1; }
  S_CTX=$(meta "Execution Context" "$f") || { warn "$base: missing '# Execution Context:' header; skipped"; return 1; }
  S_RT=$(meta "Return Type" "$f") || { warn "$base: missing '# Return Type:' header; skipped"; return 1; }
  S_ARCH=$(meta "Execution Architecture" "$f") || S_ARCH=""
  plat_meta=$(meta "Platform" "$f") || plat_meta=""
  S_CTX="${(U)S_CTX}"; S_RT="${(U)S_RT}"; S_ARCH="${(U)S_ARCH}"; plat_meta="${(U)plat_meta}"
  [[ "$S_CTX" == (SYSTEM|USER) ]] || { warn "$base: Execution Context must be SYSTEM or USER (got '$S_CTX'); skipped"; return 1; }
  [[ "$S_RT" == (INTEGER|BOOLEAN|STRING|DATETIME) ]] || { warn "$base: Return Type must be INTEGER, BOOLEAN, STRING or DATETIME (got '$S_RT'); skipped"; return 1; }
  [[ -n "$S_DESC" ]] || { warn "$base: empty description; skipped"; return 1; }
  shebang=$(head -1 "$f" | tr -d '\r' | tr '[:upper:]' '[:lower:]')
  case "$lc" in
    *.ps1) S_QT="POWERSHELL"; S_OS="WIN_RT"; S_NAME="${lc%.ps1}" ;;
    *.py)  S_QT="PYTHON"; S_OS="APPLE_OSX"; S_NAME="${lc%.py}" ;;
    *.zsh) S_QT="ZSH"; S_OS="APPLE_OSX"; S_NAME="${lc%.zsh}" ;;
    *)
      S_NAME="${lc%.sh}"
      case "$shebang" in
        *"/zsh") S_QT="ZSH"; S_OS="APPLE_OSX" ;;
        *"/python"|*"/python3") S_QT="PYTHON"; S_OS="APPLE_OSX" ;;
        *) S_QT="BASH"; S_OS="APPLE_OSX"; [[ "$plat_meta" == LINUX ]] && S_OS="LINUX" ;;
      esac ;;
  esac
  S_NAME="${S_NAME// /_}"
  [[ "$S_NAME" =~ '^[a-z0-9_.-]+$' ]] || { warn "$base: sensor name '$S_NAME' has unsupported characters; skipped"; return 1; }
  if [[ "$S_OS" == WIN_RT && "$S_ARCH" == (EITHER64OR32BIT|ONLY_32BIT|ONLY_64BIT|LEGACY) ]]; then :; else S_ARCH="EITHER64OR32BIT"; fi
  S_FILE="$f"
  return 0
}

write_sensor_body() { # builds $BODY for create (no uuid) or update (uuid in $1)
  local uuid="${1:-}" b64
  b64=$(base64 < "$S_FILE" | tr -d '\n')
  {
    printf '{"name":"%s","description":"%s","organization_group_uuid":"%s","execution_architecture":"%s",' \
      "$(jesc "$S_NAME")" "$(jesc "$S_DESC")" "$OG_UUID" "$S_ARCH"
    printf '"execution_context":"%s","platform":"%s","query_response_type":"%s","query_type":"%s","script_data":"%s"' \
      "$S_CTX" "$S_OS" "$S_RT" "$S_QT" "$b64"
    [[ -n "$uuid" ]] && printf ',"uuid":"%s"' "$uuid"
    printf '}'
  } > "$BODY"
}

events_list() { # canonical-order, space-separated; empty for SCHEDULE
  local e=""
  [[ "$TRIGGER" == SCHEDULE ]] && return 0
  (( EV_LOGIN ))      && e+="LOGIN "
  (( EV_LOGOUT ))     && e+="LOGOUT "
  (( EV_STARTUP ))    && e+="STARTUP "
  (( EV_USERSWITCH )) && e+="USER_SWITCH "
  (( EV_NET ))        && e+="NETWORK_CHANGE "
  print -rn -- "${e% }"
}
events_json() { local x out=""; for x in ${=$(events_list)}; do out+="${out:+,}\"$x\""; done; print -rn -- "$out"; }

# set_triggers UUID NAME: PUT /mdm/devicesensors/assignments/{assignment uuid} (call captured from the UEM console)
set_triggers() {
  local uuid="$1" name="$2" i j k ag="" sgs="" cur_t="" cur_e="" want_e sg ev gname="" first
  api GET "/mdm/devicesensors/$uuid/assignments" 2 || { (( N_FAILED++ )); return 1; }
  for (( i=0; i<50; i++ )); do
    [[ -n "$(jget $i.uuid)" ]] || break
    sgs=""; first=1
    for (( j=0; j<200; j++ )); do
      sg=$(jget $i.assigned_smart_groups.$j.smart_group_uuid); [[ -n "$sg" ]] || break
      sgs+="${sgs:+,}\"$sg\""
      [[ "$sg" == "$SG_UUID" ]] && first=0
    done
    if (( first == 0 )); then
      ag=$(jget $i.uuid); gname=$(jget $i.name); cur_t=$(jget $i.trigger_type); cur_e=""
      for (( k=0; k<20; k++ )); do ev=$(jget $i.event_triggers.$k); [[ -n "$ev" ]] || break; cur_e+="$ev "; done
      break
    fi
  done
  if [[ -z "$ag" ]]; then warn "  $name: not assigned to '$SG_NAME'; use --assign-only to assign it first"; (( N_SKIPPED++ )); return 0; fi
  want_e=$(events_list)
  if [[ "$cur_t" == "$TRIGGER" && "${(j: :)${(o)${=cur_e}}}" == "${(j: :)${(o)${=want_e}}}" ]]; then
    info "  $name: trigger already $TRIGGER ${want_e:+($want_e)}"; (( N_ALREADY++ )); return 0
  fi
  if (( DRY )); then info "  [dry-run] would change $name: ${cur_t:-?} (${cur_e% }) -> $TRIGGER (${want_e})"; return 0; fi
  printf '{"name":"%s","smart_group_uuids":[%s],"trigger_type":"%s","event_triggers":[%s]}' \
    "$(jesc "$gname")" "$sgs" "$TRIGGER" "$(events_json)" > "$BODY"
  if api PUT "/mdm/devicesensors/assignments/$ag" 2 "$BODY"; then good "  Trigger set on $name: $TRIGGER ${want_e:+($want_e)}"; (( N_TRIGGERED++ ))
  else (( N_FAILED++ )); fi
}

assign_sensor() { # assign_sensor UUID NAME
  local uuid="$1" name="$2" n i events=""
  [[ -n "$SG_UUID" ]] || return 0
  if (( DRY )); then info "  [dry-run] would assign $name to smart group '$SG_NAME'"; return 0; fi
  # Shape-independent check: if the smart group UUID appears anywhere in the sensor's current
  # assignments, it is already assigned (real tenants nest it inside assignment groups).
  if api GET "/mdm/devicesensors/$uuid/assignments" 2 && grep -qiF -- "$SG_UUID" "$RESP"; then
    warn "  Already assigned to smart group '$SG_NAME' (trigger unchanged; edit it in the console to change triggers)"
    (( N_ALREADY++ )); return 0
  fi
  events="$(events_json)"
  printf '{"name":"%s","smart_group_uuids":["%s"],"trigger_type":"%s","event_triggers":[%s]}' \
    "$(jesc "$SG_NAME")" "$SG_UUID" "$TRIGGER" "$events" > "$BODY"
  API_QUIET=1; api POST "/mdm/devicesensors/$uuid/assignment" 2 "$BODY"; local arc=$?; API_QUIET=0
  if (( arc == 0 )); then good "  Assigned $name to smart group '$SG_NAME'"; (( N_ASSIGNED++ ))
  elif [[ "$API_STATUS" == 400 ]] && grep -Eq '"errorCode"[[:space:]]*:[[:space:]]*5254' "$RESP"; then
    warn "  UEM says this smart group is already in an assignment group on $name; nothing changed (edit the trigger in the console)"
    (( N_ALREADY++ ))
  else bad "HTTP $API_STATUS from POST /mdm/devicesensors/$uuid/assignment: $(head -c 300 "$RESP" | tr '\n' ' ')"; (( N_FAILED++ )); fi
}

do_import() {
  [[ -d "$DIR" ]] || die "Sensor folder not found: $DIR"
  if [[ "$TRIGGER" != SCHEDULE ]] && (( ! (EV_LOGIN + EV_LOGOUT + EV_STARTUP + EV_USERSWITCH + EV_NET) )); then
    warn "Trigger type $TRIGGER without any of --login/--logout/--startup/--user-switch: no event triggers will be set."
  fi
  if [[ "$TRIGGER" == SCHEDULE ]] && (( EV_LOGIN + EV_LOGOUT + EV_STARTUP + EV_USERSWITCH + EV_NET )); then
    warn "Event flags are ignored with --trigger-type SCHEDULE."
  fi
  local -a files; local f
  for f in "$DIR"/*(N.); do
    [[ "${f:t}" == .* ]] && continue
    [[ "${(L)${f:t}}" =~ "$EXCLUDE_RE" ]] && continue
    # only script files: known extension, or any file whose first line is a shebang
    if [[ "${(L)f}" != *.(ps1|py|sh|zsh) && "$(head -c 2 "$f" 2>/dev/null)" != "#!" ]]; then continue; fi
    files+=("$f")
  done
  info "Found $#files candidate file(s) in ${DIR:A}"
  (( $#files )) || die "No sensor files found."

  load_sensors
  resolve_sg

  # ---- plan (no writes)
  local -a plan_f plan_act
  local act
  for f in "${files[@]}"; do
    parse_sensor "$f" || { (( N_SKIPPED++ )); continue; }
    if [[ -n "$PLATFORM_OS" && "$S_OS" != "$PLATFORM_OS" ]]; then
      info "$S_NAME: not a $PLATFORM_ARG sensor; skipped"; (( N_SKIPPED++ )); continue
    fi
    if [[ -n "$TIERS" ]]; then
      if [[ -z "${TIER_OF[$S_NAME]:-}" ]]; then warn "$S_NAME: not in manifest; skipped"; (( N_SKIPPED++ )); continue; fi
      if [[ ",$TIERS," != *",${TIER_OF[$S_NAME]},"* ]]; then info "$S_NAME: tier ${TIER_OF[$S_NAME]} not selected; skipped"; (( N_SKIPPED++ )); continue; fi
    fi
    if (( ASSIGN_ONLY )); then
      if [[ -n "${EXIST_UUID[$S_NAME]:-}" ]]; then act="assign"; (( SET_TRIG )) && act="triggers"; else act="missing"; fi
    elif [[ -n "${EXIST_UUID[$S_NAME]:-}" ]]; then
      if (( DO_UPDATE )); then act="update"; else act="exists"; fi
    else act="create"; fi
    plan_f+=("$f"); plan_act+=("$act")
    info "  $act  $S_NAME  ($S_QT, $S_OS, $S_CTX, $S_RT)"
  done
  local n_create=${#${(M)plan_act:#create}} n_update=${#${(M)plan_act:#update}} n_exists=${#${(M)plan_act:#exists}} n_assign=${#${(M)plan_act:#assign}} n_trig=${#${(M)plan_act:#triggers}} n_missing=${#${(M)plan_act:#missing}}
  info $'\n'"Plan for '$OG_NAME' on $SERVER: create $n_create, update $n_update, assign-only $n_assign, set-triggers $n_trig, already exist (left unchanged) $n_exists, not in UEM yet $n_missing, skipped $N_SKIPPED"
  if [[ -n "$SG_UUID" ]]; then
    if (( SET_TRIG )); then info "Set trigger $TRIGGER${$(events_list):+ ($(events_list))} on existing assignments to smart group '$SG_NAME'"
    else info "Assign created/updated sensors to smart group '$SG_NAME' (trigger: $TRIGGER)"; fi
  fi
  if (( DRY )); then
    if (( SET_TRIG )); then   # read-only: show what each assignment would change
      info ""
      local di
      for (( di=1; di<=$#plan_f; di++ )); do
        [[ "${plan_act[di]}" == triggers ]] || continue
        parse_sensor "${plan_f[di]}" && set_triggers "${EXIST_UUID[$S_NAME]}" "$S_NAME"
      done
    fi
    good "[dry-run] No changes made."; return 0
  fi
  if (( n_create + n_update + n_assign + n_trig == 0 )); then info "Nothing to do."; return 0; fi
  if (( ! YES )); then
    interactive || die "Non-interactive run: re-run with --yes to apply, or --dry-run to preview."
    confirm "Apply these changes to $SERVER ($OG_NAME)?" || { info "Cancelled. Nothing changed."; return 1; }
  fi

  # ---- apply
  local i uuid
  for (( i=1; i<=$#plan_f; i++ )); do
    parse_sensor "${plan_f[i]}" || continue
    act="${plan_act[i]}"
    info $'\n'"Working on $S_NAME"
    case "$act" in
      create)
        write_sensor_body
        if api POST "/mdm/devicesensors/" 2 "$BODY"; then
          uuid=$(jget uuid); good "  Created $S_NAME ($uuid)"; (( N_CREATED++ ))
          if [[ -n "$uuid" ]]; then assign_sensor "$uuid" "$S_NAME"; else warn "  No UUID returned; cannot assign"; fi
        else (( N_FAILED++ )); fi ;;
      update)
        uuid="${EXIST_UUID[$S_NAME]}"
        write_sensor_body "$uuid"
        if api PUT "/mdm/devicesensors/$uuid" 2 "$BODY"; then
          good "  Updated $S_NAME"; (( N_UPDATED++ )); assign_sensor "$uuid" "$S_NAME"
        else (( N_FAILED++ )); fi ;;
      assign)
        assign_sensor "${EXIST_UUID[$S_NAME]}" "$S_NAME" ;;
      triggers)
        set_triggers "${EXIST_UUID[$S_NAME]}" "$S_NAME" ;;
      missing)
        warn "  Not in UEM yet; import it first (assign-only skips it)."; (( N_SKIPPED++ )) ;;
      exists)
        warn "  Not updating existing sensor (use --update)."; (( N_SKIPPED++ )) ;;
    esac
  done
  info $'\n'"Done: created $N_CREATED, updated $N_UPDATED, assigned $N_ASSIGNED, triggers changed $N_TRIGGERED, already assigned/unchanged $N_ALREADY, skipped $N_SKIPPED, failed $N_FAILED"
  (( N_FAILED == 0 ))
}

# ---------------------------------------------------------------- main
mode="Importing"; (( DO_UPDATE )) && mode="Updating"; (( DO_EXPORT )) && mode="Exporting"; (( DO_DELETE )) && mode="DELETING"
(( DRY )) && mode="[dry-run] $mode"
info "*****************************************************************"
info "$mode sensors on $SERVER${ORG_NAME:+ (OG: $ORG_NAME)}${ORG_ID:+ (OG id: $ORG_ID)}"
info "*****************************************************************"
resolve_org
check_console_version
if [[ -n "$SHOW_ASSIGN" ]]; then
  load_sensors
  [[ -n "${EXIST_UUID[$SHOW_ASSIGN]:-}" ]] || die "Sensor '$SHOW_ASSIGN' not found in '$OG_NAME'"
  api GET "/mdm/devicesensors/${EXIST_UUID[$SHOW_ASSIGN]}/assignments" 2 || die "Could not read assignments"
  info $'\n'"Raw assignment record for $SHOW_ASSIGN (read-only):"
  plutil -convert json -r -o - "$RESP" 2>/dev/null || cat "$RESP"; print
  exit 0
fi
if (( DO_EXPORT )); then do_export; exit $?; fi
if (( DO_DELETE )); then do_delete; exit $?; fi
do_import
exit $?
