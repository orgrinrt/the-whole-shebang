#!/usr/bin/env bash
# =============================================================================
# the-whole-shebang/host/service - Keep a command running as a user service
# =============================================================================
# Part of the-whole-shebang. Built on nutshell, sourced on its own.
# https://github.com/orgrinrt/the-whole-shebang
#
# One entry for what each machine's service manager calls its own: a systemd
# user unit on Linux, a launchd agent on macOS. Either way the command starts
# when the user's session does, is started again after a failed exit (and not
# after a clean one), and on a stop is sent SIGTERM and given a given time to
# finish before it is killed. The restart time is, under systemd, the wait
# after an exit, and under launchd the shortest time between two starts. It
# runs at nice 10 under both.
#
# systemd. The unit is `Type=exec` (systemd 240 or later), so a program that
# cannot be started is a failed start rather than a success. Install turns
# lingering on for the user, so the unit outlives the login, and says in
# HOST_SERVICE_NOTE whether it could. Lingering belongs to the user rather than
# to one service, so remove leaves it as it is; `loginctl disable-linger`
# takes it back.
#
# launchd, macOS 10.10 or later. What launchd.plist(5) and launchctl(1) carry,
# and what this follows: an agent is by default of the Aqua session type,
# loaded only once the user has logged in at the GUI; one of the Background
# type may be loaded independently of a GUI login, and an agent's file applies
# only to the session types it is limited to. A user domain may exist without
# a logged-in user, and the GUI and user domains keep apart sets of services.
# So the agent is limited to Background and always loaded into the user's own
# domain, with or without a GUI login. The `Standard` process type is the same
# as naming none: macOS puts light limits on its CPU and I/O.
#
# What the pages do not say, and so is not relied on: whether a Background
# agent in the user domain is loaded again after a reboot, and whether a
# bootout has finished when it returns. Install and remove therefore take the
# label out of the GUI login and the user domain both, wherever `launchctl
# print` answers for it, and wait until it no longer does, at most
# HOST_SERVICE_SETTLE seconds. The state is read from the three-column
# `launchctl list`, which lists one domain; an agent loaded and not listed
# there is `unknown`.
#
# Every value a caller gives is written so the manager reads back the value it
# was: quoted and escaped in a unit, `%` doubled where systemd expands it and
# `$` doubled in the arguments, escaped as XML text in an agent. What neither
# format can carry is refused, with status 1 and the reason on standard error
# and in HOST_SERVICE_WHY: a name other than letters, digits, `.`, `_` and `-`
# (not first a `.` or `-`, at most 200 long), a time that is not whole
# seconds, a stop time of 0 (which both managers take as waiting forever), a
# command that is not an absolute path, a control character other than a tab
# or a newline, bytes that are not UTF-8 or are a code point past U+10FFFF or
# a Unicode noncharacter (checked with iconv where a value is
# not plain ASCII), and a description ending in a backslash. A description is
# one line: its tabs and newlines become blanks.
#
# `host_service_put` writes the file whole, mode 0644, making its directory;
# `host_service_dir` names the one each manager reads per user.
#
# POSIX with `local`. Each manager is a program asked through `deps`, so a test
# puts fakes on PATH; `HOST_ROOT` is the root `/run/systemd/system` is looked
# for under, and `HOST_SLEEP` the one second of waiting.
#
# Usage:
#   use shebang::host::service
#
#   m="$(host_service_manager)" || exit 1
#   f="$(host_service_file "$m" demo "$(host_service_dir "$m")")"
#   t="$(host_service_text "$m" demo "a demo loop" 60 600 "$PATH" /opt/demo/run --loop)" || exit 1
#   host_service_put "$f" "$t" || printf '%s\n' "$HOST_SERVICE_WHY"
#   host_service_install "$m" demo "$f" || printf '%s\n' "$HOST_SERVICE_WHY"
# =============================================================================

[ -n "${_SHEBANG_HOST_SERVICE_SH:-}" ] && return 0
_SHEBANG_HOST_SERVICE_SH=1

use deps os xdg

HOST_ROOT="${HOST_ROOT:-}"
# Why the last call failed, in the manager's words where it was the manager.
HOST_SERVICE_WHY=""
# What the last install did beside loading the service: lingering, under systemd.
HOST_SERVICE_NOTE=""
# One second of waiting. A function, so a test can count instead of sleep.
HOST_SLEEP="${HOST_SLEEP:-sleep}"
# Seconds an agent taken out is given to be gone; 10 where it is not a number.
HOST_SERVICE_SETTLE="${HOST_SERVICE_SETTLE:-10}"

#[pub]
# The service manager of this machine: `launchd` on macOS, `systemd` where
# systemd runs and the user's manager answers. Else nothing, and status 1 where
# there is no manager, 2 where systemd runs and no user manager can be reached.
# Usage: host_service_manager -> "systemd"
host_service_manager() {
    if os_is_macos && deps_has launchctl; then printf 'launchd\n'; return 0; fi
    deps_has systemctl && [ -d "${HOST_ROOT}/run/systemd/system" ] || return 1
    deps_run systemctl --user show-environment >/dev/null 2>&1 || return 2
    printf 'systemd\n'
}

#[pub]
# The directory the manager reads a user's services from.
# Usage: host_service_dir systemd -> "/home/u/.config/systemd/user"
host_service_dir() {
    case "$1" in
        systemd) printf '%s/systemd/user\n' "$(xdg_config_home)" ;;
        launchd) printf '%s/Library/LaunchAgents\n' "$HOME" ;;
        *) return 1 ;;
    esac
}

#[pub]
# The file of service <name> in <dir>.
# Usage: host_service_file launchd demo ~/Library/LaunchAgents -> ".../demo.plist"
host_service_file() {
    case "$1" in
        systemd) printf '%s/%s.service\n' "$3" "$2" ;;
        launchd) printf '%s/%s.plist\n' "$3" "$2" ;;
        *) return 1 ;;
    esac
}

_host_service_refuse() {
    HOST_SERVICE_WHY="$1"
    printf 'host_service: %s\n' "$1" >&2
    return 1
}

_host_service_name_ok() {
    case "$1" in
        ""|.*|-*|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]*)
            _host_service_refuse "a name is letters, digits, '.', '_' and '-', not first a '.' or '-': [$1]"; return 1 ;;
    esac
    [ "${#1}" -le 200 ] || { _host_service_refuse "a name is at most 200 characters"; return 1; }
}

# 0 where <value> holds a control byte other than a tab or a newline, in any
# locale.
_host_service_cntrl() {
    [ -n "$(printf '%s' "$1" | LC_ALL=C tr -d '\t\n -~\200-\377')" ]
}

# 0 where <value> is UTF-8 of characters both managers take; 2 where it holds
# bytes past ASCII and there is no iconv to read them with.
#
# iconv passes two kinds that are still refused: a code point past U+10FFFF
# (lead byte F4 then 90 to BF, or a lead byte F5 to FF), which is no XML
# character, and the Unicode noncharacters U+FDD0 to U+FDEF and the last two
# code points of each plane, which systemd takes for text that is not UTF-8.
# They are found in the bytes written out in hex, so no locale bears on it.
_host_service_utf8() {
    local hex
    [ -z "$(printf '%s' "$1" | LC_ALL=C tr -d '\000-\177')" ] && return 0
    deps_has iconv || return 2
    printf '%s' "$1" | deps_run iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 || return 1
    hex=" $(printf '%s' "$1" | od -An -v -tx1 | tr -s ' \n' '  ') "
    case "$hex" in
        *" f4 "[9ab]?" "*|*" f"[56789abcdef]" "*) return 1 ;;
        *" ef b7 "[9a]?" "*|*" ef bf b"[ef]" "*) return 1 ;;
        *" f"[01234]" "[89ab]"f bf b"[ef]" "*) return 1 ;;
    esac
    return 0
}

_host_service_value_ok() { # <what> <value>
    if _host_service_cntrl "$2"; then _host_service_refuse "a control character in $1"; return 1; fi
    _host_service_utf8 "$2"
    case $? in
        0) return 0 ;;
        2) _host_service_refuse "no iconv to check that $1 is UTF-8" ;;
        *) _host_service_refuse "$1 is not UTF-8 of characters both managers take" ;;
    esac
    return 1
}

# Usage: _host_service_check <name> <description> <restart s> <stop s> <PATH> <command> [<arg>...]
_host_service_check() {
    local v
    _host_service_name_ok "$1" || return 1
    case "$3" in ""|*[!0123456789]*|??????????*) _host_service_refuse "the restart wait is whole seconds: [$3]"; return 1 ;; esac
    case "$4" in ""|*[!0123456789]*|??????????*) _host_service_refuse "the stop wait is whole seconds: [$4]"; return 1 ;; esac
    [ "$4" -ge 1 ] || { _host_service_refuse "a stop wait of 0 is waiting forever under both managers"; return 1; }
    case "$6" in /*) ;; *) _host_service_refuse "the command is an absolute path: [$6]"; return 1 ;; esac
    case "$2" in *\\) _host_service_refuse "a description cannot end in a backslash, which a unit reads as joining the next line"; return 1 ;; esac
    _host_service_value_ok "the description" "$2" || return 1
    _host_service_value_ok "the PATH" "$5" || return 1
    _host_service_value_ok "the command" "$6" || return 1
    shift 6
    for v in "$@"; do _host_service_value_ok "an argument" "$v" || return 1; done
    return 0
}

# Prints <value> as one field of a file reads it back. The modes:
#   xml      XML text: `&`, `<` and `>` as entities.
#   comment  XML comment: tabs and newlines as blanks, no `--`, no `-` last.
#   desc     Description=: tabs and newlines as blanks, `%` doubled.
#   env      inside the quotes of Environment=: C escapes, `%` doubled.
#   cmd      the program of ExecStart=, which is never variable-expanded: as env.
#   exec     an argument of ExecStart=: as env, and `$` doubled.
_host_service_esc() { # <mode> <value>
    local mode="$1" s="$2" c o p="" out="" nl='
' tab='	'
    while [ -n "$s" ]; do
        c="${s%"${s#?}"}"; s="${s#?}"; o="$c"
        case "$mode:$c" in
            xml:'&') c='&amp;' ;;
            xml:'<') c='&lt;' ;;
            xml:'>') c='&gt;' ;;
            exec:'$') c='$$' ;;
            exec:'\'|cmd:'\'|env:'\') c='\\' ;;
            exec:'"'|cmd:'"'|env:'"') c='\"' ;;
            exec:"$nl"|cmd:"$nl"|env:"$nl") c='\n' ;;
            exec:"$tab"|cmd:"$tab"|env:"$tab") c='\t' ;;
            exec:%|cmd:%|env:%|desc:%) c='%%' ;;
            desc:"$nl"|desc:"$tab"|comment:"$nl"|comment:"$tab") c=' ' ;;
            comment:-) [ "$p" = - ] && c=' -' ;;
        esac
        out="$out$c"; p="$o"
    done
    [ "$mode" = comment ] && case "$out" in *-) out="$out " ;; esac
    printf '%s' "$out"
}

# One word of ExecStart=, in mode `cmd` for the program or `exec` for an
# argument.
_host_service_word() { # <mode> <value>
    case "$2" in
        ';') printf '\\;' ;;
        ''|*[[:space:]\"\'\\]*) printf '"'; _host_service_esc "$1" "$2"; printf '"' ;;
        *) _host_service_esc "$1" "$2" ;;
    esac
}

#[pub]
# The unit or agent text for running <command> as service <name>; 1 with
# HOST_SERVICE_WHY, written nowhere, where a value cannot be carried.
# Usage: host_service_text <manager> <name> <description> <restart s> <stop s> <PATH> <command> [<arg>...]
host_service_text() {
    local m="$1" name="$2" desc="$3" restart="$4" stop="$5" path="$6" a mode=cmd sep=""
    HOST_SERVICE_WHY=""
    case "$m" in systemd|launchd) ;; *) _host_service_refuse "no service manager [$m]"; return 1 ;; esac
    [ $# -ge 7 ] || { _host_service_refuse "no command to run"; return 1; }
    shift 6
    _host_service_check "$name" "$desc" "$restart" "$stop" "$path" "$@" || return 1
    case "$m" in
        systemd)
            printf '[Unit]\n'
            if [ -n "$desc" ]; then printf 'Description='; _host_service_esc desc "$desc"; printf '\n'; fi
            printf '\n[Service]\nType=exec\n'
            if [ -n "$path" ]; then printf 'Environment="PATH='; _host_service_esc env "$path"; printf '"\n'; fi
            printf 'ExecStart='
            for a in "$@"; do printf '%s' "$sep"; _host_service_word "$mode" "$a"; sep=" "; mode=exec; done
            printf '\nRestart=on-failure\nRestartSec=%s\nKillMode=mixed\nTimeoutStopSec=%s\nNice=10\n\n' "$restart" "$stop"
            printf '[Install]\nWantedBy=default.target\n' ;;
        launchd)
            printf '<?xml version="1.0" encoding="UTF-8"?>\n'
            printf '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
            printf '<plist version="1.0">\n<dict>\n'
            printf '  <key>Label</key>\n  <string>'; _host_service_esc xml "$name"; printf '</string>\n'
            if [ -n "$desc" ]; then printf '  <!-- '; _host_service_esc comment "$desc"; printf ' -->\n'; fi
            printf '  <key>ProgramArguments</key>\n  <array>\n'
            for a in "$@"; do printf '    <string>'; _host_service_esc xml "$a"; printf '</string>\n'; done
            printf '  </array>\n'
            if [ -n "$path" ]; then
                printf '  <key>EnvironmentVariables</key>\n  <dict>\n    <key>PATH</key>\n    <string>'
                _host_service_esc xml "$path"
                printf '</string>\n  </dict>\n'
            fi
            printf '  <key>LimitLoadToSessionType</key>\n  <string>Background</string>\n'
            printf '  <key>RunAtLoad</key>\n  <true/>\n'
            printf '  <key>KeepAlive</key>\n  <dict>\n    <key>SuccessfulExit</key>\n    <false/>\n  </dict>\n'
            printf '  <key>ThrottleInterval</key>\n  <integer>%s</integer>\n' "$restart"
            printf '  <key>ExitTimeOut</key>\n  <integer>%s</integer>\n' "$stop"
            printf '  <key>ProcessType</key>\n  <string>Standard</string>\n'
            printf '  <key>Nice</key>\n  <integer>10</integer>\n'
            printf '</dict>\n</plist>\n' ;;
    esac
}

#[pub]
# Writes <text> to <file> whole: into a file of its own beside it, mode 0644,
# then moved over it, making the directory first. 1 with HOST_SERVICE_WHY
# where it cannot.
# Usage: host_service_put <file> <text>
host_service_put() {
    local dir tmp
    HOST_SERVICE_WHY=""
    case "$1" in */*) dir="${1%/*}" ;; *) dir=. ;; esac
    mkdir -p "${dir:-/}" 2>/dev/null || { _host_service_refuse "cannot make the directory $dir"; return 1; }
    tmp="$(mktemp "${dir:-}/.${1##*/}.XXXXXX" 2>/dev/null)" || { _host_service_refuse "cannot write in $dir"; return 1; }
    if ! printf '%s\n' "$2" > "$tmp" 2>/dev/null; then
        rm -f "$tmp"; _host_service_refuse "cannot write in $dir"; return 1
    fi
    if ! { chmod 644 "$tmp" && mv -f "$tmp" "$1"; } 2>/dev/null; then
        rm -f "$tmp"; _host_service_refuse "cannot put $1 in place"; return 1
    fi
}

# Runs a manager's command; on failure the command and its words go into
# HOST_SERVICE_WHY.
_host_service_run() {
    local out rc
    out="$(deps_run "$@" 2>&1)"; rc=$?
    [ "$rc" -eq 0 ] && return 0
    HOST_SERVICE_WHY="$*: ${out:-exit status $rc}"
    return 1
}

# Takes agent <label> out of the GUI login and the user domain of <uid>,
# wherever launchd answers for it, and waits until it no longer does. Sets the
# caller's `gone` where it took one out.
_host_service_takeout() { # <uid> <label>
    local d target n settle="$HOST_SERVICE_SETTLE"
    case "$settle" in ""|*[!0123456789]*) settle=10 ;; esac
    for d in gui user; do
        target="$d/$1/$2"
        deps_run launchctl print "$target" >/dev/null 2>&1 || continue
        _host_service_run launchctl bootout "$target" || return 1
        gone="; the agent loaded before was taken out"
        n=0
        while deps_run launchctl print "$target" >/dev/null 2>&1; do
            n=$(( n + 1 ))
            if [ "$n" -gt "$settle" ]; then
                HOST_SERVICE_WHY="$target is still loaded ${settle}s after its bootout"
                return 1
            fi
            "$HOST_SLEEP" 1
        done
    done
    return 0
}

_host_service_linger() {
    local who out
    deps_has loginctl || { HOST_SERVICE_NOTE="no loginctl, so no lingering: the service stops at logout"; return 0; }
    who="$(id -un)"
    if out="$(deps_run loginctl enable-linger "$who" 2>&1)"; then
        HOST_SERVICE_NOTE="lingering is on for $who, so the service outlives the login"
    else
        HOST_SERVICE_NOTE="lingering could not be turned on for $who, so the service stops at logout: ${out:-no reason given}"
    fi
}

#[pub]
# Loads the service from <file> and starts it, or starts it again where it ran.
# 1 with HOST_SERVICE_WHY where the manager refused; a unit whose start failed
# is left disabled. HOST_SERVICE_NOTE says what was done about lingering.
# Usage: host_service_install <manager> <name> <file>
host_service_install() {
    local uid gone=""
    HOST_SERVICE_WHY="" HOST_SERVICE_NOTE=""
    _host_service_name_ok "$2" 2>/dev/null || return 1
    [ -f "$3" ] || { HOST_SERVICE_WHY="no file at $3"; return 1; }
    case "$1" in
        systemd)
            # enable reads the file, and restart runs what the reload read.
            _host_service_run systemctl --user daemon-reload || return 1
            _host_service_run systemctl --user enable "$2.service" || return 1
            if ! _host_service_run systemctl --user restart "$2.service"; then
                deps_run systemctl --user disable --now "$2.service" >/dev/null 2>&1 \
                    || HOST_SERVICE_WHY="$HOST_SERVICE_WHY; and it is still enabled"
                return 1
            fi
            _host_service_linger
            return 0 ;;
        launchd)
            uid="$(id -u)"
            _host_service_takeout "$uid" "$2" || return 1
            # A label disabled once stays so across boots, and is never loaded.
            _host_service_run launchctl enable "user/$uid/$2" || return 1
            _host_service_run launchctl bootstrap "user/$uid" "$3" || { HOST_SERVICE_WHY="$HOST_SERVICE_WHY$gone"; return 1; }
            return 0 ;;
        *) HOST_SERVICE_WHY="no service manager $1"; return 1 ;;
    esac
}

#[pub]
# Stops the service, unloads it and takes its file. Nothing installed is a
# success; 1 with HOST_SERVICE_WHY where the manager refused, and then the file
# is left where it was.
# Usage: host_service_remove <manager> <name> <file>
host_service_remove() {
    local gone=""
    HOST_SERVICE_WHY=""
    _host_service_name_ok "$2" 2>/dev/null || return 1
    case "$1" in
        systemd)
            [ -f "$3" ] || return 0
            _host_service_run systemctl --user disable --now "$2.service" || return 1
            rm -f "$3" || { HOST_SERVICE_WHY="cannot remove $3"; return 1; }
            _host_service_run systemctl --user daemon-reload || return 1 ;;
        launchd)
            _host_service_takeout "$(id -u)" "$2" || return 1
            rm -f "$3" || { HOST_SERVICE_WHY="cannot remove $3"; return 1; } ;;
        *) HOST_SERVICE_WHY="no service manager $1"; return 1 ;;
    esac
}

#[pub]
# One word: `running`, `stopped`, `not installed`, or `unknown` with status 1
# where the manager cannot be asked. Under launchd an agent loaded in neither
# domain is `stopped`; one loaded is read from the three-column job list, whose
# PID column is `-` for a job not running, and is `unknown` where that list,
# which shows one domain, does not hold it.
# Usage: host_service_state <manager> <name> <file> -> "running"
host_service_state() {
    local out pid st label uid d loaded="" tab='	'
    _host_service_name_ok "$2" 2>/dev/null || return 1
    [ -f "$3" ] || { printf 'not installed\n'; return 0; }
    case "$1" in
        systemd)
            out="$(deps_run systemctl --user is-active "$2.service" 2>/dev/null)"
            case "$out" in
                active|reloading) printf 'running\n' ;;
                "") printf 'unknown\n'; return 1 ;;
                *) printf 'stopped\n' ;;
            esac ;;
        launchd)
            uid="$(id -u)"
            for d in gui user; do
                deps_run launchctl print "$d/$uid/$2" >/dev/null 2>&1 && loaded=1
            done
            [ -n "$loaded" ] || { printf 'stopped\n'; return 0; }
            out="$(deps_run launchctl list 2>/dev/null)" || { printf 'unknown\n'; return 1; }
            while IFS="$tab" read -r pid st label; do
                [ "$label" = "$2" ] || continue
                case "$pid" in ""|*[!0123456789]*) printf 'stopped\n' ;; *) printf 'running\n' ;; esac
                return 0
            done <<EOF
$out
EOF
            printf 'unknown\n'; return 1 ;;
        *) return 1 ;;
    esac
}
