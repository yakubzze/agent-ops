#!/usr/bin/env bash
#
# agent-ops · claude sessions
#
# Lists your most recent Claude Code sessions from every folder, newest first,
# and resumes the one you pick from the folder it belongs to.
#
# Claude Code files each session under the folder it was started in, and
# `claude --resume <id>` resumes it only from that folder. From anywhere else
# it prints the cd command to run instead. `/resume` can list every project
# with Ctrl+A, but it also sends you back to the shell to change folder
# (Claude Code 2.1.334, checked 2026-12-03). This does both steps. Your shell
# is back where it was when Claude Code exits.
#
# It reads Claude Code's session transcripts, an undocumented format, and never
# writes to them. It reads at most the first 64 KiB and the last 256 KiB of a
# transcript, so a large session does not slow it down. Tested with Claude Code
# 2.1.322 to 2.1.334. If the format changes, titles go missing or a session
# cannot be placed in a folder; nothing is written either way.
#
# A session marked with a dot is open in another window. Opening it twice lets
# two windows write to one session, so it asks first, and --pick refuses.
#
# Search ignores letter case and the accents of Polish and common Western
# European letters, so "zolw" finds "Żółw".
#
# Exit codes:
#   0  listed or cancelled; once resumed, Claude Code's own exit code
#   1  the session's folder is gone, claude is not on PATH, the number is not
#      in the list, a transcript folder cannot be read, or --pick chose a
#      session that is open elsewhere
#   2  invalid input or no Claude Code projects folder
#
# Usage:
#   ./claude-sessions.sh [words to search] [--count N] [--list] [--pick N]
#                        [--dry-run] [--config-dir DIR]
#
# For a short command, in ~/.zshrc or ~/.bashrc:
#   alias cr="$HOME/git/agent-ops/scripts/claude-sessions.sh"

set -uo pipefail

HEAD_BYTES=65536
TAIL_BYTES=262144
COUNT=15
LIST=0
PICK=""
DRY_RUN=0
CONFIG_DIR=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
NEEDLE=""
UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.jsonl$'
SEP=$'\037'

usage_error() {
  printf 'claude-sessions: %s\n' "$1" >&2
  printf 'Usage: claude-sessions.sh [words to search] [--count N] [--list] [--pick N] [--dry-run] [--config-dir DIR]\n' >&2
  exit 2
}

fail() {
  printf 'claude-sessions: %s\n' "$1" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case $1 in
    -h | --help)
      sed -n '3,/^$/s/^# \{0,1\}//p' "$0"
      exit 0
      ;;
    -l | --list) LIST=1 ;;
    -n | --count)
      [ $# -ge 2 ] || usage_error "$1 requires a value"
      COUNT=$2
      shift
      ;;
    -p | --pick)
      [ $# -ge 2 ] || usage_error "$1 requires a value"
      PICK=$2
      shift
      ;;
    --dry-run) DRY_RUN=1 ;;
    --config-dir)
      if [ $# -lt 2 ] || [ -z "$2" ]; then usage_error "$1 requires a non-empty value"; fi
      CONFIG_DIR=$2
      shift
      ;;
    --)
      shift
      while [ $# -gt 0 ]; do
        NEEDLE="${NEEDLE:+$NEEDLE }$1"
        shift
      done
      break
      ;;
    -*) usage_error "unknown option: $1" ;;
    *) NEEDLE="${NEEDLE:+$NEEDLE }$1" ;;
  esac
  shift
done

case $COUNT in '' | *[!0-9]*) usage_error '--count must be 1 or more.' ;; esac
COUNT=$((10#$COUNT))
[ "$COUNT" -ge 1 ] || usage_error '--count must be 1 or more.'
if [ -n "$PICK" ]; then
  case $PICK in *[!0-9]*) usage_error '--pick must be 1 or more.' ;; esac
  PICK=$((10#$PICK))
  [ "$PICK" -ge 1 ] || usage_error '--pick must be 1 or more.'
fi
[ "$LIST" -eq 1 ] && [ -n "$PICK" ] && usage_error '--list and --pick cannot be combined.'

PROJECTS_DIR=$CONFIG_DIR/projects
[ -d "$PROJECTS_DIR" ] || usage_error "no Claude Code projects folder at $PROJECTS_DIR"
PROJECTS_DIR=$(CDPATH='' cd -P -- "$PROJECTS_DIR" && pwd -P) || usage_error "cannot enter $CONFIG_DIR/projects"

INTERACTIVE=1
if [ "$LIST" -eq 1 ] || [ -n "$PICK" ]; then INTERACTIVE=0; fi

if [ -t 1 ]; then
  WIDTH=$(tput cols 2>/dev/null) || WIDTH=100
  DIM='\033[2m'
  GREEN='\033[32m'
  RESET='\033[0m'
else
  WIDTH=100
  DIM=''
  GREEN=''
  RESET=''
fi
case $WIDTH in '' | *[!0-9]*) WIDTH=100 ;; esac
[ "$WIDTH" -ge 50 ] || WIDTH=50

if stat -c %Y / >/dev/null 2>&1; then
  file_mtime() { stat -c %Y "$1"; }
else
  file_mtime() { stat -f %m "$1"; }
fi

# Reads the start, the end and the title side file of one transcript; prints
# cwd, title, last prompt and a search match flag, separated by \037. Runs
# under LC_ALL=C, where most awks see bytes and UTF-8 passes through untouched.
# An awk that reads UTF-8 whatever the locale counts "é" as one character, and
# then needs no byte arithmetic; "chars" tells the two apart.
# shellcheck disable=SC2016  # An awk program, not shell.
EXTRACT_AWK='
BEGIN {
  chars = (length("é") == 1)
  if (!chars) for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i
  # Kept in step with the table in claude-sessions.ps1.
  nacc = split("ą Ą ć Ć ę Ę ł Ł ń Ń ó Ó ś Ś ź Ź ż Ż ä Ä ö Ö ü Ü ß á Á à À â Â é É è È ê Ê ë Ë í Í î Î ï Ï ô Ô ú Ú ù Ù û Û ç Ç ñ Ñ", acc, " ")
  split("a a c c e e l l n n o o s s z z z z a a o o u u ss a a a a a a e e e e e e e e i i i i i i o o u u u u u u c c n n", base, " ")
  folder = ENVIRON["CS_FOLDER"]
  needle = ENVIRON["CS_NEEDLE"]
  part = 0
}
function hexval(h,   i, v, d) {
  v = 0
  for (i = 1; i <= 4; i++) {
    d = index("0123456789abcdef", lower(substr(h, i, 1))) - 1
    if (d < 0) return -1
    v = v * 16 + d
  }
  return v
}
function utf8(code) {
  if (chars || code < 128) return sprintf("%c", code)
  if (code < 2048) return sprintf("%c%c", 192 + int(code / 64), 128 + code % 64)
  return sprintf("%c%c%c", 224 + int(code / 4096), 128 + int(code / 64) % 64, 128 + code % 64)
}
function unescape(s,   out, i, n, c, code) {
  out = ""
  n = length(s)
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (c != "\\" || i == n) { out = out c; continue }
    i++
    c = substr(s, i, 1)
    if (c == "n" || c == "r" || c == "t" || c == "b" || c == "f") out = out " "
    else if (c == "u") {
      code = hexval(substr(s, i + 1, 4))
      i += 4
      if (code < 32 || (code >= 55296 && code < 57344)) out = out " "
      else out = out utf8(code)
    } else out = out c
  }
  return out
}
# ASCII only: some awks lowercase bytes as Latin-1, which breaks UTF-8.
function lower(s,   out, i, c, k) {
  out = ""
  for (i = 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    k = index("ABCDEFGHIJKLMNOPQRSTUVWXYZ", c)
    out = out (k ? substr("abcdefghijklmnopqrstuvwxyz", k, 1) : c)
  }
  return out
}
function oneline(s) {
  gsub(/[ \t\r\n]+/, " ", s)
  sub(/^ /, "", s)
  sub(/ $/, "", s)
  return s
}
# Claude Code names a session folder after its working directory this way:
# every UTF-16 unit that is not an ASCII letter or digit becomes "-".
function slug(s,   out, i, n, c, o) {
  if (chars) {
    gsub(/[^A-Za-z0-9]/, "-", s)
    return s
  }
  out = ""
  n = length(s)
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    o = ord[c] + 0
    if (o < 128) out = out (c ~ /[A-Za-z0-9]/ ? c : "-")
    else if (o >= 240) out = out "--"
    else if (o >= 192) out = out "-"
  }
  return out
}
function fold(s,   i) {
  s = lower(s)
  for (i = 1; i <= nacc; i++) gsub(acc[i], base[i], s)
  return s
}
function field(line, key,   re) {
  re = "\"" key "\":\"([^\"\\\\]|\\\\.)*\""
  if (!match(line, re)) return ""
  return substr(line, RSTART + length(key) + 4, RLENGTH - length(key) - 5)
}
function add(v,   j) {
  for (j = 1; j <= nc; j++) if (cand[j] == v) return
  cand[++nc] = v
}
$0 == "\036" { part = 1; next }
$0 == "\035" { part = 2; next }
part == 2 {
  v = field($0, "customTitle")
  if (v != "") side = v
  next
}
{
  if (substr($0, 1, 9) == "{\"type\":\"") {
    if (index($0, "{\"type\":\"custom-title\"") == 1) { v = field($0, "customTitle"); if (v != "") custom = v }
    else if (index($0, "{\"type\":\"agent-name\"") == 1) { v = field($0, "agentName"); if (v != "") agent = v }
    else if (index($0, "{\"type\":\"ai-title\"") == 1) { v = field($0, "aiTitle"); if (v != "") ai = v }
    else if (index($0, "{\"type\":\"last-prompt\"") == 1) { v = field($0, "lastPrompt"); if (v != "") prompt = v }
    else if (index($0, "{\"type\":\"relocated\"") == 1) { v = field($0, "relocatedCwd"); if (v != "") reloc = v }
  }
  rest = $0
  while (match(rest, /"cwd":"([^"\\]|\\.)*"/)) {
    v = substr(rest, RSTART + 7, RLENGTH - 8)
    if (part) tail[++nt] = v
    else head[++nh] = v
    rest = substr(rest, RSTART + RLENGTH)
  }
}
END {
  if (custom == "") custom = side
  nc = 0
  if (reloc != "") cand[++nc] = reloc
  for (i = nt; i >= 1; i--) add(tail[i])
  for (i = 1; i <= nh; i++) add(head[i])
  if (nc == 0) exit
  cwd = ""
  for (i = 1; i <= nc; i++) {
    u = unescape(cand[i])
    if (lower(slug(u)) == lower(folder)) { cwd = u; break }
  }
  if (cwd == "") cwd = unescape(cand[1])
  p = oneline(unescape(prompt))
  title = oneline(unescape(custom))
  if (title == "") title = oneline(unescape(agent))
  if (title == "") title = oneline(unescape(ai))
  if (title == "") title = p
  if (title == "") exit
  ok = 1
  if (needle != "") ok = index(fold(title "\n" p "\n" cwd), fold(needle)) > 0
  printf "%s\037%s\037%s\037%d\n", cwd, title, p, ok
}
'

# Lays out the rows: number, age, mark, title, last prompt and folder, one per
# line, separated by \037. Widths count UTF-8 characters, not bytes; "chars"
# works as in EXTRACT_AWK.
# shellcheck disable=SC2016  # An awk program, not shell.
FORMAT_AWK='
BEGIN {
  FS = "\037"
  chars = (length("é") == 1)
  if (!chars) for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i
}
function ulen(s,   i, n, o) {
  if (chars) return length(s)
  n = 0
  for (i = 1; i <= length(s); i++) { o = ord[substr(s, i, 1)] + 0; if (o < 128 || o >= 192) n++ }
  return n
}
function ucut(s, w,   i, n, o, out) {
  if (chars) return substr(s, 1, w)
  n = 0
  out = ""
  for (i = 1; i <= length(s); i++) {
    o = ord[substr(s, i, 1)] + 0
    if (o < 128 || o >= 192) { n++; if (n > w) break }
    out = out substr(s, i, 1)
  }
  return out
}
function ulast(s, w,   i, n, o) {
  if (chars) return substr(s, length(s) - w + 1)
  n = 0
  for (i = length(s); i >= 1; i--) {
    o = ord[substr(s, i, 1)] + 0
    if (o < 128 || o >= 192) { n++; if (n == w) break }
  }
  if (i < 1) i = 1
  return substr(s, i)
}
function pad(s, w,   n) {
  n = ulen(s)
  while (n < w) { s = s " "; n++ }
  return s
}
function limit(s, w) {
  if (ulen(s) <= w) return pad(s, w)
  if (w <= 1) return ucut(s, w)
  return ucut(s, w - 1) "…"
}
{
  row[NR] = $0
  if (ulen($6) > fw) fw = ulen($6)
}
END {
  if (fw > 24) fw = 24
  tw = width - 17 - fw
  if (tw < 10) tw = 10
  for (r = 1; r <= NR; r++) {
    split(row[r], f, "\037")
    dot = " "
    if (f[3] == "R") { dot = green "●" reset; running = 1 }
    else if (f[3] == "M") { dot = dim "×" reset; missing = 1 }
    cell = limit(f[4], tw)
    if (f[5] != "" && f[5] != f[4] && ulen(f[4]) + 8 <= tw)
      cell = f[4] " · " dim limit(f[5], tw - ulen(f[4]) - 3) reset
    label = f[6]
    if (ulen(label) > fw) label = "…" ulast(label, fw - 1)
    printf "%3d  %s%s%s %s %s  %s%s%s\n", f[1], dim, pad(f[2], 6), reset, dot, cell, dim, label, reset
  }
  if (running) printf "     %s●%s open in another window\n", green, reset
  if (missing) printf "     %s×%s folder no longer exists\n", dim, reset
}
'

RUNNING=" "

load_running() {
  # Claude Code records each running session as <config>/sessions/<pid>.json.
  local file pid sid
  RUNNING=" "
  for file in "$CONFIG_DIR"/sessions/*.json; do
    [ -f "$file" ] || continue
    pid=$(grep -o '"pid":[0-9]*' "$file" 2>/dev/null | head -n 1 | cut -d: -f2)
    sid=$(grep -o '"sessionId":"[^"]*"' "$file" 2>/dev/null | head -n 1 | cut -d'"' -f4)
    if [ -z "$pid" ] || [ -z "$sid" ]; then continue; fi
    if kill -0 "$pid" 2>/dev/null; then RUNNING="$RUNNING$sid:$pid "; fi
  done
}

running_pid() {
  local rest
  case $RUNNING in
    *" $1:"*)
      rest=${RUNNING#*" $1:"}
      printf '%s' "${rest%% *}"
      ;;
  esac
}

read_session() {
  # $1 = transcript, $2 = the name of the folder that holds it
  local side=${1%.jsonl}/custom-title.json
  {
    head -c "$HEAD_BYTES" "$1" || exit 1
    printf '\n\036\n'
    tail -c "$TAIL_BYTES" "$1" || exit 1
    if [ -f "$side" ]; then
      printf '\n\035\n'
      cat "$side" 2>/dev/null
      printf '\n'
    fi
  } | CS_FOLDER=$2 CS_NEEDLE=$NEEDLE LC_ALL=C awk "$EXTRACT_AWK"
}

format_age() {
  local s=$1
  if [ "$s" -lt 60 ]; then
    printf 'now'
  elif [ "$s" -lt 3600 ]; then
    printf '%d min' $((s / 60))
  elif [ "$s" -lt 86400 ]; then
    printf '%d h' $((s / 3600))
  else
    printf '%d d' $((s / 86400))
  fi
}

folder_label() {
  local path=$1 trimmed=$1 home=${HOME%/}
  while :; do
    case $trimmed in
      */ | *\\) trimmed=${trimmed%?} ;;
      *) break ;;
    esac
  done
  if [ "$trimmed" = "$home" ]; then
    printf '~'
    return
  fi
  case $trimmed in
    */* | *\\*) printf '%s' "${trimmed##*[/\\]}" ;;
    *) printf '%s' "$path" ;;
  esac
}

N=0
UNREADABLE=0

find_sessions() {
  local listing dir file name id folder record cwd title prompt match now seen=" "
  N=0
  UNREADABLE=0
  load_running
  # A folder that cannot be listed would hide its sessions without a word.
  for dir in "$PROJECTS_DIR"/*/; do
    [ -d "$dir" ] || continue
    if [ ! -r "$dir" ] || [ ! -x "$dir" ]; then fail "cannot list ${dir%/}"; fi
  done
  listing=$(ls -t "$PROJECTS_DIR"/*/*.jsonl 2>/dev/null) || true
  now=$(date +%s)
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    [ "$N" -lt "$COUNT" ] || break
    name=${file##*/}
    [[ $name =~ $UUID_RE ]] || continue
    id=${name%.jsonl}
    case $seen in *" $id "*) continue ;; esac
    seen="$seen$id "
    if [ ! -r "$file" ]; then
      UNREADABLE=$((UNREADABLE + 1))
      continue
    fi
    folder=${file%/*}
    folder=${folder##*/}
    if ! record=$(read_session "$file" "$folder"); then
      UNREADABLE=$((UNREADABLE + 1))
      continue
    fi
    [ -n "$record" ] || continue
    IFS=$SEP read -r cwd title prompt match <<EOF
$record
EOF
    [ "$match" = 1 ] || continue
    IDS[N]=$id
    CWDS[N]=$cwd
    TITLES[N]=$title
    PROMPTS[N]=$prompt
    AGES[N]=$(format_age $((now - $(file_mtime "$file"))))
    PIDS[N]=$(running_pid "$id")
    N=$((N + 1))
  done <<EOF
$listing
EOF
}

show_sessions() {
  local i mark rows=""
  for ((i = 0; i < N; i++)); do
    if [ -n "${PIDS[i]}" ]; then
      mark=R
    elif [ ! -d "${CWDS[i]}" ]; then
      mark=M
    else
      mark=-
    fi
    rows+="$((i + 1))$SEP${AGES[i]}$SEP$mark$SEP${TITLES[i]}$SEP${PROMPTS[i]}$SEP$(folder_label "${CWDS[i]}")"$'\n'
  done
  printf '%s' "$rows" | LC_ALL=C awk -v width="$WIDTH" -v dim="$DIM" -v green="$GREEN" -v reset="$RESET" "$FORMAT_AWK"
  if [ "$UNREADABLE" -gt 0 ]; then
    printf '     %s transcript(s) could not be read and are not listed.\n' "$UNREADABLE"
  fi
}

resume() {
  local i=$1 answer warning
  local cwd=${CWDS[i]} id=${IDS[i]} pid=${PIDS[i]} title=${TITLES[i]}
  [ -d "$cwd" ] || fail "the folder of this session no longer exists: $cwd"
  if [ -n "$pid" ]; then
    warning="This session is open in another window (process $pid). Opening it here too lets two windows write to one session."
    [ "$INTERACTIVE" -eq 1 ] || fail "$warning Close it there first."
    printf '%s\n' "$warning"
    read -r -p 'Open it here anyway? [y/N]: ' answer </dev/tty || exit 0
    case $(printf '%s' "$answer" | tr '[:upper:]' '[:lower:]') in
      y | yes | t | tak) ;;
      *) exit 0 ;;
    esac
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'cd %s\nclaude --resume %s\n' "$cwd" "$id"
    exit 0
  fi
  command -v claude >/dev/null 2>&1 || fail 'claude is not on PATH.'
  printf 'Resuming "%s" in %s\n' "$title" "$cwd"
  cd "$cwd" || fail "cannot enter $cwd"
  exec claude --resume "$id"
}

while :; do
  find_sessions
  if [ "$N" -eq 0 ]; then
    if [ -n "$NEEDLE" ]; then
      printf 'No sessions match "%s".\n' "$NEEDLE"
    else
      printf 'No Claude Code sessions under %s.\n' "$PROJECTS_DIR"
    fi
    if [ "$INTERACTIVE" -eq 0 ]; then
      [ -z "$PICK" ] || exit 1
      exit 0
    fi
  else
    if [ -n "$NEEDLE" ]; then
      printf 'Sessions matching "%s", newest first:\n' "$NEEDLE"
    else
      printf 'Recent Claude Code sessions, newest first:\n'
    fi
    show_sessions
    [ "$LIST" -eq 0 ] || exit 0
  fi

  if [ -n "$PICK" ]; then
    choice=$PICK
  else
    read -r -p 'Number to resume, words to search, Enter to quit: ' choice </dev/tty || exit 0
  fi
  choice=${choice#"${choice%%[![:space:]]*}"}
  choice=${choice%"${choice##*[![:space:]]}"}
  [ -n "$choice" ] || exit 0
  case $choice in
    *[!0-9]*)
      NEEDLE=$choice
      continue
      ;;
  esac
  number=$((10#$choice))
  if [ "$number" -lt 1 ] || [ "$number" -gt "$N" ]; then
    [ -z "$PICK" ] || fail "there is no session number $number in the list."
    printf 'There is no session number %s.\n' "$number"
    continue
  fi
  resume $((number - 1))
done
