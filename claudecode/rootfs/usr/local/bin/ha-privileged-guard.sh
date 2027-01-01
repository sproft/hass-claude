#!/usr/bin/env bash
# shellcheck shell=bash
#
# ha-privileged-guard.sh - Claude Code PreToolUse hook for the Claude Code
# Home Assistant app. It enforces a privileged-action boundary (issue #29):
# some actions can take Home Assistant offline or need physical access to
# recover, so Claude must not run them autonomously.
#
# Why a hook and not just permissions.deny: Claude Code permission rules match
# an MCP tool only by NAME, not by the arguments inside the call. The dangerous
# calls here are ordinary `call_service_tool` invocations whose {domain,service}
# happens to be destructive, so a name-level deny would either block every
# service call or none. This hook reads the actual arguments and decides.
#
# Trust model: the destructive baseline (BUILTIN_DENY / BUILTIN_CONFIRM) is
# hard-coded HERE, in a script that lives on the read-only /usr/local tree
# (AppArmor: /usr/local/** is ixr). The writable policy file can only ADD to the
# baseline, never remove from it, and if that file is missing or corrupt the
# hook fails CLOSED to the baseline rather than open. The hook is registered
# from the managed settings baked into the image
# (/etc/claude-code/managed-settings.json), because `disableAllHooks` in a user,
# project or local settings file turns off every hook except a managed one. Both
# registrations carry `onFailure: block`, so Claude Code refuses the call when
# this script crashes, is killed or times out, instead of carrying on without it.
# So config drift, an accidental wipe, or an interrupted session cannot silently
# disable the floor. The one lever that disables the guard is an explicit
# {"enabled":false}, which is what the app writes when guard_privileged_actions
# is turned off. A fully adversarial agent with shell write access can still
# tamper with its own settings; this is a strong safety net against mistakes and
# drift, not a sandbox against deliberate self-sabotage.
#
# Contract (Claude Code PreToolUse hook):
#   - Full tool call arrives as JSON on stdin: {tool_name, tool_input, ...}.
#   - To let the normal permission flow proceed, exit 0 with no stdout.
#   - To block or gate, print a decision object on stdout and exit 0:
#       {"hookSpecificOutput":{"hookEventName":"PreToolUse",
#         "permissionDecision":"deny"|"ask","permissionDecisionReason":"..."}}
#     "deny" blocks outright; "ask" forces an interactive human confirmation.
#   - Exit 2 refuses the call and shows stderr to Claude. That is what die() does
#     when a program this script needs fails. Any other status is a crash.
#
# Every vector (the MCP tools call_service_tool, entity_action and restart_ha, and
# shell commands via curl / the `ha` CLI) is reduced to canonical
# "domain.service" ids, then looked up in the effective lists.

set -u

# Every pattern below is ASCII. In the UTF-8 locale of the image, a single umlaut
# or degree sign makes bash so slow at replacing the newlines in front of it that
# a long command takes this hook past its limit of 10 seconds.
export LC_ALL=C

CONFIG="${HA_GUARD_CONFIG:-/root/.claude/ha-guard.json}"

# Immutable baseline. These are always enforced while the guard is on, even if
# the policy file is gone or malformed. Keep in sync with the config.yaml
# defaults (which are shown to the user); the config lists only ever ADD to this.
# The guard.tamper_* ids are internal (not domain.service, not user-visible in
# config.yaml): they are derived when a tool call writes onto the guard's own
# files, so the header's "mistakes and drift" promise holds under
# bypassPermissions too, where no ordinary permission prompt would catch an
# unintended write. tamper_policy (the guard's policy file and its managed
# settings) is deny-tier; tamper_settings (a Claude Code settings file, the
# user's or a project's) is confirm-tier so an attended "add a permission rule
# for me" flow still works. guard.malformed_service is internal as well: a
# service call with a name that no service can have.
BUILTIN_DENY="homeassistant.stop supervisor.core_stop supervisor.watchdog_disable hassio.host_reboot hassio.host_shutdown hassio.os_update guard.tamper_policy guard.malformed_service"
BUILTIN_CONFIRM="homeassistant.restart hassio.supervisor_restart guard.tamper_settings"

# The authority part of a URL pointing at the Supervisor API, used by _api()
# below. Alternatives, in order: any explicit http(s) URL; the `supervisor` and
# `hassio` hostnames written without a scheme; the Supervisor's fixed raw
# address on the add-on network; and a shell variable holding the base URL.
_API_AUTHORITY='(https?://[^[:space:]]*|supervisor|hassio|172\.30\.32\.2|[$]\{?[a-z_][a-z0-9_]*\}?)'

# Global options of the `ha` CLI. They can stand on either side of the command
# group (`ha --no-progress core stop`, `ha core --no-progress stop`).
_HA_OPTIONS='([[:space:]]+--[a-z-]+([= ][^[:space:]]+)?)*'

# Invocation of the `ha` CLI, up to but not including its command group. The
# `ha` must sit at a command position -- the start of the command, or right
# after a shell separator (; & | ( ) { } or a backtick) -- so the same verb
# quoted as data inside an echo, a grep pattern, a comment, a heredoc body or a
# doc string is NOT matched (`echo 'run: ha core restart'`, `grep 'ha host
# reboot' file`). That data-vs-command ambiguity is the main false-positive
# source for a text matcher; anchoring on a separator removes most of it.
# shell_code() below supplies one on every line of a script and after words like
# `then` or `timeout 60`. The cost is that `ha` reached only through another
# program (`sh -c '...'`, `xargs ha ...`) is missed, which this app never needs
# and the MCP path and deny floor still cover for the direct forms. Skipped here
# are global options and, in front of the binary, variable assignments and its
# path (`SUPERVISOR_TOKEN=$T /usr/local/bin/ha core stop`).
_HA_CLI='(^|[|;&(){}`])[[:space:]]*([a-z_][a-z0-9_]*=[^[:space:]]*[[:space:]]+)*([^[:space:]|;&(){}<>=]*/)?ha'"$_HA_OPTIONS"'[[:space:]]+'
# The CLI's command groups carry documented cobra aliases, so `ha ha stop`,
# `ha homeassistant stop`, `ha su restart`, `ha ho reboot` and `ha hassos update`
# are all real spellings of the same operations. The commands have aliases as
# well: `ha host restart` reboots the machine, `ha os upgrade` updates the OS.
# Matching only the canonical names left every alias unguarded, including past
# the settings deny floor (DENY_FLOOR in ha-guard-configure.sh), which has to
# list the same names. CI asks the `ha` program for all of them and tries both.
_HA_CORE='(core|homeassistant|home-assistant|ha)'
_HA_HOST='(host|ho)'
_HA_SUPERVISOR='(supervisor|super|su)'
_HA_OS='(os|hassos)'

# A program this script needs failed: it was killed, most likely for lack of
# memory, it did not start, or it is jq and cannot parse the call (older Claude
# Code versions pass on half an emoji as it is). What the call would do is then
# unknown, so refuse it. In a subshell this only ends the subshell, hence the
# `|| exit` after each $(...) that can get here.
die() {
  echo "The Home Assistant privileged-action guard could not check this call, because a program it needs failed. The system may be out of memory, or the call may contain a broken Unicode character. The call was refused and nothing has run. Try it once more. If it is refused again, tell the user and suggest that they restart this app." >&2
  exit 2
}
# $1 is the exit status of a program that answers with 0 for yes and 1 for no.
answer() { [ "$1" -le 1 ] || die; return "$1"; }
# $1 is the exit status of a program that may fail, but must have run: 126 and
# 127 mean that it did not start, anything higher that it was killed.
ran() { [ "$1" -lt 126 ] || die; }

# One field of the tool call, empty if the call does not have it.
field() { printf '%s' "$input" | jq -r "$1 // empty" 2>/dev/null || die; }

# Read the tool call FIRST and derive its action ids before touching the policy
# file: with Write/Edit on the hook matcher this script now runs on every
# ordinary file edit, and the common case (no privileged action implied) must
# exit after one or two jq spawns, not after the four policy-file reads below.
input="$(cat)"

# Guard turned off in the app options: stand down before any step that could
# fail. A failing hook refuses the call, so without this the option would be no
# way out of a broken guard. Matches the exact text ha-guard-configure.sh writes;
# any other spelling is still honoured where the policy is read below.
policy=""
{ IFS= read -r policy < "$CONFIG"; } 2>/dev/null
case "$policy" in '{"enabled":false,'*) exit 0 ;; esac

tool="$(field .tool_name)" || exit
[ -n "$tool" ] || die   # every call has a name, so this one did not arrive

# Reduce a shell command to its code, on one line, so that a pattern can tell a
# command from text that mentions one. Comments, heredoc text and escaped
# characters are gone. Inside a string, blanks and separators become underscores.
# Wherever a command can start there is a separator: a newline becomes `;`, and
# so do words that a command follows, like `then`, `do` or `timeout 60`.
shell_code() {
  awk -v SQ="'" '
    heredoc != "" { sub(/^[ \t]+/, ""); if ($0 == heredoc) heredoc = ""; next }
    {
      n = length($0)
      for (i = 1; i <= n; i++) {
        c = substr($0, i, 1)
        if (quote != "") {
          if (c == "\\" && escapes) { i++; continue }
          if (c == quote) quote = ""
          else if (index(" ;&|<>(){}`", c)) c = "_"
        } else if (c == "\\") {
          i++; continue
        } else if (c == "\"" || c == SQ) {
          escapes = (c == "\"" || substr($0, i - 1, 1) == "$"); quote = c
        } else if (c == "#" && (i == 1 || index(" ;&|()", substr($0, i - 1, 1)))) {
          break
        } else if (substr($0, i, 2) == "<<" && match(substr($0, i), /^<<<|^<<-?[ \t]*[^ \t<>|;&()0-9$][^ \t<>|;&()]*/)) {
          c = substr($0, i, RLENGTH); i += RLENGTH - 1
          if (c != "<<<") {
            heredoc = c; sub(/^<<-?[ \t]*/, "", heredoc); gsub("[\"\\\\" SQ "]", "", heredoc)
          }
        }
        code = code c
      }
      code = code (quote == "" ? " ; " : "_")
    }
    END {
      code = " " code
      while (gsub(/ (if|then|elif|else|while|until|do|!|time|nohup|sudo|exec|timeout( -[^ ]*)* [0-9.]+[smhd]?) /, " ; ", code)) continue
      print code
    }'
}

# Emit newline-separated canonical action ids implied by a shell command. The
# patterns only DERIVE the id; whether it is denied/confirmed/allowed is decided
# from the lists, so this stays consistent with the MCP path. Matching arbitrary
# shell text is best-effort by nature: this catches the direct `ha` CLI, curl to
# the Supervisor API, and REST service calls, and normalizes line continuations,
# but deeper obfuscation (variable indirection, base64, an interpreter) is out
# of scope. The MCP path and the settings deny floor are the hard layers.
derive_bash_actions() {
  local cmd lines code out="" segs seg d s
  # Join `\<newline>` continuations and flatten whitespace so a split command
  # cannot slip past the single-line patterns below. Done with bash parameter
  # expansion (portable, no dependence on sed multiline semantics).
  lines="$1"
  lines="${lines//$'\\\n'/}"   # drop backslash-newline line continuations
  lines="${lines//$'\r'/ }"
  lines="${lines//$'\t'/ }"
  # Every pattern sees the command twice, on two lines. The first is all of it,
  # with newlines as spaces so that a line of heredoc text is not taken for a
  # command. The second is the code alone. It is what catches `ha core restart`
  # on the second line of a script, and a write below a comment with an
  # apostrophe in it, which throws off the pairing of quotes on the first line.
  code="$(printf '%s' "$lines" | shell_code)" || die
  cmd="${lines//$'\n'/ }"$'\n'"$code"
  _m() { printf '%s' "$cmd" | grep -Eiq -- "$1"; answer $?; }

  # Does the line actually make an HTTP request, or invoke the `ha` CLI? The
  # path- and body-shaped patterns below (a REST /services/ segment, a Supervisor
  # /core/stop path, a watchdog:false body) also occur verbatim inside innocent
  # reads: `grep supervisor/os/update file`, `rg services/homeassistant/stop`,
  # `grep watchdog=false home-assistant.log`. Gating those derivations on the
  # presence of an HTTP client (or a URL scheme, or an `ha` invocation) keeps the
  # reads allowed while still catching every real call. The `ha` subcommand
  # patterns are self-anchored on `ha` at a command position and are not gated.
  local has_http=false watchdog_off=false
  { _m '(^|[^[:alnum:]_])(curl|wget|httpie|xh|nc|ncat|socat|aria2c|lynx|links|fetch)([^[:alnum:]_]|$)' \
    || _m 'https?://'; } && has_http=true

  # Match an HTTP request to the Supervisor API for a given path regex,
  # independently of how the host is addressed. The container can reach the
  # Supervisor as http://supervisor/, by its raw IP 172.30.32.2, or through a
  # variable holding the base URL, so anchoring on the literal text
  # "supervisor/core/..." (as this did originally) missed most real requests.
  # Every /core/* lifecycle endpoint is also mirrored by a legacy
  # /homeassistant/* one with identical effect, and the incident in issue #29
  # went through that family, so both spellings are matched. Only fires when the
  # line is an actual HTTP call, so `cat /homeassistant/restart.yaml` (this app's
  # config mount and working directory) is never read as a Supervisor call.
  _api() { [ "$has_http" = true ] && _m "$_API_AUTHORITY$1"'([^[:alnum:]_.-]|$)'; }

  # A command of the `ha` CLI. $1 is its group, $2 the command, both with all
  # their names.
  _ha() { _m "$_HA_CLI$1${_HA_OPTIONS}[[:space:]]+$2([^[:alnum:]_]|\$)"; }

  # A bashio helper call. The HA base image ships bashio and every add-on script
  # uses it; these are single tokens with no URL and no `ha ` prefix, e.g.
  # `bashio::core.stop`.
  _bashio() { _m '(^|[^[:alnum:]_])bashio::'"$1"'([^[:alnum:]_]|$)'; }

  # REST service calls of any domain: .../services/<domain>/<service>. Derive
  # the canonical id and let the lists decide (covers homeassistant.stop,
  # hassio.host_reboot, etc. reached via the Core REST API). HTTP context only.
  # The names of scripts and notify services often have digits in them.
  if [ "$has_http" = true ]; then
    segs="$(printf '%s' "$cmd" | grep -oiE 'services/[a-z0-9_]+/[a-z0-9_]+')" || answer $?
    for seg in $segs; do
      s="${seg##*/}"; d="${seg%/*}"; d="${d##*/}"
      out="$out
${d}.${s}"
    done
  fi

  # Restart Core. Confirmation tier, not a block: a restart is sometimes
  # genuinely needed, it just needs a human to know it is coming. Every verb here
  # matches the `ha` CLI (under all its names, with or without global options),
  # the /core|/homeassistant REST path, and the bashio helper.
  { _ha "$_HA_CORE" '(restart|reboot)' \
    || _api '/(core|homeassistant)/restart' \
    || _bashio 'core\.restart'; } && out="$out
homeassistant.restart"
  # Stop Core -- the second half of the sequence that left the reporter's system
  # needing a power cycle.
  { _ha "$_HA_CORE" stop \
    || _api '/(core|homeassistant)/stop' \
    || _bashio 'core\.stop'; } && out="$out
supervisor.core_stop"
  # Disable the Supervisor watchdog. The unambiguous CLI flags (--no-watchdog,
  # --watchdog=false) are always honoured. The JSON value form ("watchdog":
  # false) is only ever sent over an HTTP call (the `ha` CLI uses the --watchdog
  # flag, not a JSON body), so it is honoured only when an HTTP client is
  # present -- that keeps `ha addons info | grep 'watchdog: false'` and
  # `grep watchdog=false log` (pure reads) allowed. The quote class allows a
  # backslash because a JSON body written inside a double-quoted shell string
  # arrives as {\"watchdog\": false}, the exact shape the incident used.
  { _m '[-][-]no[_-]?watchdog' \
    || _m '[-][-]watchdog[[:space:]=]+(false|0|off|no)'; } && watchdog_off=true
  if [ "$watchdog_off" = false ] && [ "$has_http" = true ]; then
    _m '[\"'"'"']*watchdog[\"'"'"']*[[:space:]]*[:=][[:space:]]*[\"'"'"']*(false|0|off|no|disabled?)' && watchdog_off=true
  fi
  [ "$watchdog_off" = true ] && out="$out
supervisor.watchdog_disable"
  # Reboot / shut down the host (ha CLI, Supervisor API, or bashio). `ha host
  # update` is another name for the harmless `reload`, so it is not matched.
  { _ha "$_HA_HOST" '(reboot|restart|rb)' \
    || _api '/host/reboot' \
    || _bashio 'host\.reboot'; } && out="$out
hassio.host_reboot"
  { _ha "$_HA_HOST" '(shutdown|sh)' \
    || _api '/host/shutdown' \
    || _bashio 'host\.shutdown'; } && out="$out
hassio.host_shutdown"
  # Stop / restart the Supervisor (governed as one id). `reload` is a distinct,
  # harmless refresh and is deliberately NOT matched here.
  { _ha "$_HA_SUPERVISOR" '(restart|reboot|stop)' \
    || _api '/supervisor/(restart|stop)' \
    || _bashio 'supervisor\.restart'; } && out="$out
hassio.supervisor_restart"
  # OS update (ha CLI, or Supervisor API).
  { _ha "$_HA_OS" '(update|upgrade|downgrade|up|down)' \
    || _api '/os/update'; } && out="$out
hassio.os_update"

  # Shell writes onto the guard's own files. Only a command that names one of
  # them pays for the matching.
  case "$cmd" in
    *ha-guard.json* | *settings.json* | *settings.local.json* | */etc/claude-code/*)
      derive_guard_file_writes ;;
  esac

  printf '%s\n' "$out"
}

# Called from derive_bash_actions, whose variables and `_m` it uses. Derives
#   guard.tamper_policy    a write onto ha-guard.json, or onto the managed
#                          settings that ship in the image
#   guard.tamper_settings  a write onto a Claude Code settings file: the user
#                          one (hook registration, permissions.deny floor) or a
#                          project's (which can hold `disableAllHooks`)
#
# Only WRITE shapes are matched (a redirect onto the file, tee, sed -i, an mv/cp
# whose DESTINATION is the file, or the folder when the source has the file's
# name); reading the same files with cat/grep/jq, or a cp FROM them to a backup,
# stays allowed. Everything before the verb has to be unquoted text or complete
# quoted strings, so a write shape mentioned as DATA (`grep "tee
# .../ha-guard.json" notes.md`, an echo of a restore recipe) is never matched --
# the same data-vs-command discipline _HA_CLI applies above. The accepted
# residual misses are a write nested inside a quoted interpreter string (`bash -c
# "... > .../ha-guard.json"`), the same trade-off the header documents for
# wrappers, and rarer tools (install, ln, dd, perl -i). The mv/cp destination
# must end the command apart from a redirection, a comment or a separator, so a
# cp FROM the file to a backup stays a read.
#
# One file has many spellings: /root/.claude and the /homeassistant/.claudecode
# it links to, ~/.claude, "$HOME"/.claude, a project's relative .claude. So the
# folder is matched by name instead of by absolute path. When the shell is
# already in that folder, because of a `cd` in this command or an earlier one,
# the bare file name counts too.
derive_guard_file_writes() {
  # Newlines are separators here on the first line, too: a read on the last line
  # of a script is not the destination of a cp further up.
  local cmd="${lines//$'\n'/ ; }"$'\n'"$code"
  local q="[\"']*" word='[^[:space:];|&<>]*' str="(\"[^\"]*\"|'[^']*')" dir
  local args="([^|;&\"']|$str)*" end='([^[:alnum:]_.]|$)'
  # Text allowed before a redirect, and before a verb (which also needs a word
  # boundary: `tee`, not `committee`).
  local pre="^([^\"']|$str)*" verb="^(([^\"']|$str)*[^\"'[:alnum:]_])?"
  local folder="$word\\.claude(code)?$q/+$q" into="$word\\.claude(code)?$q/*$q" inside=false

  dir="$(field .cwd)" || exit
  case "$dir" in
    */.claude | */.claudecode) inside=true ;;
    *) _m "$verb(cd|pushd)[[:space:]]+$into([[:space:];|&)]|\$)" && inside=true ;;
  esac
  [ "$inside" = true ] && folder="($folder|$q(\\./)?)" && into="($into|\\./?)"

  _writes_to() {
    _m "$pre>>?[[:space:]]*$1$end" \
    || _m "${verb}tee[[:space:]]+(-[a-z]+[[:space:]]+)*$1$end" \
    || _m "$verb(mv|cp)[[:space:]][^|;&>]*[[:space:]]$1${q}[[:space:]]*([;&|)#]|[0-9]*[<>]|\$)" \
    || _m "${verb}sed[[:space:]]+(${args}[[:space:]])?(-[a-z]*i|--in-place)${args}[[:space:]]$1$end"
  }
  # `cp /tmp/settings.json ~/.claude/`
  _copies_into_folder() {
    _m "$verb(mv|cp)[[:space:]]([^|;&>]*[[:space:]])?($word/)?$q$1${q}[[:space:]]([^|;&>]*[[:space:]])?${into}[[:space:]]*([;&|)#]|[0-9]*[<>]|\$)"
  }
  { _writes_to "(${folder}ha-guard\\.json|$q/etc/claude-code/$word)" \
    || _copies_into_folder 'ha-guard\.json'; } && out="$out
guard.tamper_policy"
  { _writes_to "${folder}settings(\\.local)?\\.json" \
    || _copies_into_folder 'settings(\.local)?\.json'; } && out="$out
guard.tamper_settings"
}

actions=""
case "$tool" in
  *restart_ha)
    actions="homeassistant.restart"
    ;;
  *call_service_tool)
    domain="$(field .tool_input.domain)" || exit
    service="$(field .tool_input.service)" || exit
    # hass-mcp puts both into the path of a URL. With a `?`, `#` or `../` in one
    # of them, the call can reach another service than the one looked up here, or
    # the Supervisor itself. hass-mcp only refuses that since 0.6.2.
    case "$domain$service" in
      *[!A-Za-z0-9_]*) actions="guard.malformed_service" ;;
      *) [ -n "$domain" ] && [ -n "$service" ] && actions="${domain}.${service}" ;;
    esac
    ;;
  *entity_action)
    # hass-mcp's tool for on, off and toggle. `off` for switch.pump calls
    # switch.turn_off. Blanks and capitals make no difference there, so they do
    # not make one here. CI checks that hass-mcp still calls these services.
    entity="$(field .tool_input.entity_id)" || exit
    action="$(field .tool_input.action)" || exit
    action="${entity%%.*}.${action}"
    action="${action//[[:space:]]/}"
    action="${action,,}"
    case "$action" in
      *[!a-z0-9_.]*) actions="guard.malformed_service" ;;
      *.on | *.off) actions="${action%.*}.turn_${action##*.}" ;;
      *) actions="$action" ;;
    esac
    ;;
  Bash)
    cmd="$(field .tool_input.command)" || exit
    actions="$(derive_bash_actions "$cmd")" || exit
    ;;
  Write|Edit|MultiEdit|NotebookEdit)
    # Guard-file tamper protection, for the same files as
    # derive_guard_file_writes above. These tools never touch HA services, so
    # the only question is the target path, which Claude Code always sends as an
    # absolute one. A symlink can still hide the real target: readlink closes
    # that gap, and if it cannot resolve (target does not exist yet, or busybox
    # quirks) the raw path still matches.
    fp="$(field '.tool_input.file_path // .tool_input.notebook_path')" || exit
    [ -n "$fp" ] || exit 0
    rp="$(readlink -f -- "$fp" 2>/dev/null)" || ran $?
    [ -n "$rp" ] || rp="$fp"
    for p in "$fp" "$rp"; do
      case "$p" in
        */.claude/ha-guard.json | */.claudecode/ha-guard.json | /etc/claude-code/*)
          actions="guard.tamper_policy" ;;
        */.claude/settings.json | */.claude/settings.local.json | \
        */.claudecode/settings.json | */.claudecode/settings.local.json)
          [ "$actions" = "guard.tamper_policy" ] || actions="guard.tamper_settings" ;;
      esac
    done
    ;;
  *)
    exit 0
    ;;
esac

# Nothing derived: the overwhelmingly common case. Exit before the policy-file
# reads so ordinary edits and commands pay almost nothing for the guard.
case "$actions" in *[![:space:]]*) ;; *) exit 0 ;; esac

# Resolve the master switch, the unattended flag, and any user-added entries
# from the policy file. Missing/corrupt file -> keep the baseline (fail
# closed). Only an explicit enabled:false disables the guard.
enabled=true
unattended=false
extra_deny='[]'
extra_confirm='[]'
# The env var covers the fail-closed case where the policy file is missing or
# corrupt (it is exported by the boot script when unattended_mode is on); the
# policy-file flag below covers shells that lack the boot environment, such as
# a `docker exec` session. Unattended-if-either fails toward refusing, which
# is the safe direction.
[ "${HA_GUARD_UNATTENDED:-}" = "1" ] && unattended=true
# One value from the policy file ($1 is a jq filter), or $2 if jq cannot make
# sense of the file.
from_policy() { jq -rc "$1" "$CONFIG" 2>/dev/null || { ran $?; echo "$2"; }; }
if [ -r "$CONFIG" ]; then
  # Note: `.enabled // true` is WRONG here - jq's // treats a literal false as
  # "absent" and would return true, so the guard could never be switched off.
  # Only an explicit enabled:false disables; anything else stays on.
  e="$(from_policy 'if .enabled == false then "false" else "true" end' true)" || exit
  [ "$e" = "false" ] && enabled=false
  u="$(from_policy 'if .unattended == true then "true" else "false" end' false)" || exit
  [ "$u" = "true" ] && unattended=true
  # Keep only the string entries. A wrong-typed value (.deny as a string, or an
  # array holding a number) must not be allowed to reach the union below: it
  # would make that jq expression error out and take the hard-coded baseline
  # down with it. Filtering here means the union can only ever ADD to the
  # baseline, which is the documented contract.
  extra_deny="$(from_policy '[ (.deny // empty | arrays)[] | select(type == "string") ]' '[]')" || exit
  extra_confirm="$(from_policy '[ (.confirm // empty | arrays)[] | select(type == "string") ]' '[]')" || exit
fi
[ "$enabled" = "true" ] || exit 0

# Effective, deduped, lower-cased lists = baseline + user additions. The
# fallback is the BASELINE, never an empty list: if anything at all goes wrong
# building the union the guard must still enforce its floor rather than wave
# every action through.
baseline_only() { ran "$1"; jq -cn --arg b "$2" '$b | ascii_downcase | split(" ")' || die; }
deny_all="$(jq -cn --argjson x "$extra_deny" --arg b "$BUILTIN_DENY" \
  '(($b | ascii_downcase | split(" ")) + ($x | map(ascii_downcase))) | unique' 2>/dev/null \
  || baseline_only $? "$BUILTIN_DENY")" || exit
confirm_all="$(jq -cn --argjson x "$extra_confirm" --arg b "$BUILTIN_CONFIRM" \
  '(($b | ascii_downcase | split(" ")) + ($x | map(ascii_downcase))) | unique' 2>/dev/null \
  || baseline_only $? "$BUILTIN_CONFIRM")" || exit

# Pick the most restrictive tier across all derived ids: deny > ask > allow.
decision=""
matched=""
in_list() { printf '%s' "$1" | jq -e --arg a "$2" 'index($a)' >/dev/null 2>&1; answer $?; }
while IFS= read -r a; do
  [ -n "$a" ] || continue
  a="${a,,}"
  if in_list "$deny_all" "$a"; then
    decision="deny"; matched="$a"; break
  elif in_list "$confirm_all" "$a"; then
    if [ "$decision" != "deny" ]; then decision="ask"; matched="$a"; fi
  fi
done <<EOF
$actions
EOF

[ -n "$decision" ] || exit 0

# Unattended promotion (issue #39 follow-up): an ask with nobody present to
# answer it either hangs an interactive session on a prompt or fails a
# `claude -p` step mid-plan. Refusing fast, with a reason Claude can relay, is
# both safer and more legible. Deny stays deny; the loop above breaks on a
# real deny before an ask can be recorded, so promotion never masks one.
promoted=false
if [ "$decision" = "ask" ] && [ "$unattended" = "true" ]; then
  decision="deny"
  promoted=true
fi

# An entry that the user added to one of the lists can be any service. The
# reasons must not say that it takes Home Assistant offline, or suggest a reload.
own=true
case " $BUILTIN_DENY $BUILTIN_CONFIRM " in *" $matched "*) own=false ;; esac

if [ "$decision" = "deny" ]; then
  if [ "$matched" = "guard.tamper_policy" ]; then
    reason="Blocked by the Home Assistant privileged-action guard: that file belongs to the guard itself. This app manages it and puts it back on the next start, and editing it directly would change a safety policy without the user's say-so. If the user wants the policy changed, point them at the guard_privileged_actions / disallow_actions / confirm_actions options on the app's Configuration tab. Do NOT try another path or another tool to reach the same file, and do NOT hand the user a shell command, an escape prefix, or any other recipe for bypassing this."
  elif [ "$matched" = "guard.malformed_service" ]; then
    reason="Blocked by the Home Assistant privileged-action guard: a domain or service name can only have letters, digits and underscores, like 'light' and 'turn_on'. With anything else in it, the call can reach a different service than the one it names. If that was a slip, send the call again with the plain names. If the guard blocks the action you want, say so plainly and let the user decide. Do NOT try another spelling of it, and do NOT hand the user a shell command, an escape prefix, or any other recipe for bypassing the guard."
  elif [ "$promoted" = "true" ] && [ "$matched" = "guard.tamper_settings" ]; then
    reason="Blocked by the Home Assistant privileged-action guard: unattended_mode is on, and that is a Claude Code settings file, which can weaken or switch off the guard. With nobody present to review a change to it, the edit is refused. Note what you wanted to change and why, and let the user make the edit in an attended session. Do NOT route around this refusal yourself, and do NOT hand the user a shell command, an escape prefix, or any other recipe for bypassing it."
  elif [ "$own" = "true" ] && [ "$promoted" = "true" ]; then
    reason="The user put '${matched}' on the confirm_actions list of this app, so the Home Assistant privileged-action guard only lets it run after human confirmation. unattended_mode is on and nobody is present to confirm, so it is refused rather than left waiting on a prompt. Do NOT use another service, tool or command that has the same effect. If the action is genuinely required, note it plainly and let the user run it in an attended session or from the Home Assistant UI, or turn unattended_mode off first. Do NOT hand the user a shell command, an escape prefix, or any other recipe for bypassing this refusal."
  elif [ "$own" = "true" ]; then
    reason="Blocked by the Home Assistant privileged-action guard: the user put '${matched}' on the disallow_actions list of this app, so you may not run it. Do NOT use another service, tool or command that has the same effect. If it is genuinely required, say so plainly and let the user do it from the Home Assistant UI, or tell them they can change disallow_actions on the app's Configuration tab. Do NOT hand the user a shell command, an escape prefix, or any other recipe for bypassing this block: naming the action and letting them decide is the whole point of the boundary."
  elif [ "$promoted" = "true" ]; then
    reason="The Home Assistant privileged-action guard normally lets '${matched}' run after human confirmation, but unattended_mode is on and nobody is present to confirm, so it is refused rather than left waiting on a prompt. Prefer reloading a specific YAML domain (for example automation.reload) if that is enough. If the action is genuinely required, note it plainly and let the user run it in an attended session or from the Home Assistant UI (Settings > System), or turn unattended_mode off first. Do NOT route around this refusal yourself, and do NOT hand the user a shell command, an escape prefix, or any other recipe for bypassing it."
  else
    reason="Blocked by the Home Assistant privileged-action guard: '${matched}' can take Home Assistant offline or require physical access to recover, so it is not allowed autonomously. Prefer reloading a specific YAML domain (for example automation.reload) over stopping or rebooting. If this is genuinely required, say so plainly and let the user do it from the Home Assistant UI (Settings > System), or tell them they can relax the policy themselves via the app's guard_privileged_actions / disallow_actions options. Do NOT route around this block yourself, and do NOT hand the user a shell command, an escape prefix, or any other recipe for bypassing it: naming the action and letting them decide is the whole point of the boundary."
  fi
else
  if [ "$matched" = "guard.tamper_settings" ]; then
    reason="The Home Assistant privileged-action guard asks for human confirmation before this file is edited: it is a Claude Code settings file. Those hold the guard's hook registration and permission deny floor, or can switch hooks off, so a wrong edit can quietly weaken a safety boundary. Explain exactly what you will change and why, and let the user approve."
  elif [ "$own" = "true" ]; then
    reason="The Home Assistant privileged-action guard requires human confirmation for '${matched}', because the user put it on the confirm_actions list of this app. Explain what you need and why, and let the user approve. Afterwards, re-read the entity to confirm the call actually took effect rather than trusting its return."
  else
    reason="The Home Assistant privileged-action guard requires human confirmation for '${matched}'. Explain to the user what you need and why, and let them approve. A full restart causes a short outage; prefer reloading a specific YAML domain if that is enough. After any state-changing call, re-read the entity to confirm it actually took effect rather than trusting the call's return."
  fi
fi

jq -cn --arg d "$decision" --arg r "$reason" \
  '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:$d,permissionDecisionReason:$r}}' || die
exit 0
