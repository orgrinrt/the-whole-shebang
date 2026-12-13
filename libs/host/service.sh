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
# after a clean one), waits a given time between starts, and on a stop is sent
# SIGTERM and given a given time to finish before it is killed. Under systemd
# lingering is asked for, so the unit outlives the login; a launchd agent lives
# as long as the user's session, which on macOS is the login.
#
# The file is written by the caller, from `host_service_text`, into the
# directory it chooses; `host_service_dir` names the one each manager reads per
# user. `host_service_manager` says which manager a machine has, or none.
#
# POSIX. Each manager is a program asked through `deps`, so a test puts fakes
# on PATH; `HOST_ROOT` is the root `/run/systemd/system` is looked for under.
#
# Usage:
#   use shebang::host::service
#
#   m="$(host_service_manager)" || exit 1
#   f="$(host_service_file "$m" demo "$(host_service_dir "$m")")"
#   host_service_text "$m" demo "a demo loop" 60 600 "$PATH" /opt/demo/run --loop > "$f"
#   host_service_install "$m" demo "$f" || printf '%s\n' "$HOST_SERVICE_WHY"
# =============================================================================

[ -n "${_SHEBANG_HOST_SERVICE_SH:-}" ] && return 0
_SHEBANG_HOST_SERVICE_SH=1

use deps os xdg

HOST_ROOT="${HOST_ROOT:-}"
# Why the last install or remove failed, in the manager's words.
HOST_SERVICE_WHY=""

#[pub]
# The service manager of this machine: `launchd` on macOS, `systemd` where
# systemd is running, else nothing and status 1.
# Usage: host_service_manager -> "systemd"
host_service_manager() {
    if os_is_macos && deps_has launchctl; then printf 'launchd\n'; return 0; fi
    if deps_has systemctl && [ -d "${HOST_ROOT}/run/systemd/system" ]; then printf 'systemd\n'; return 0; fi
    return 1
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

# A string as XML text.
_host_service_xml() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

# An argument as systemd reads one on ExecStart: quoted where it holds a blank
# or a quote, with the quote and the backslash escaped.
_host_service_arg() {
    case "$1" in
        *[[:space:]\"\\]*|"") printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')" ;;
        *) printf '%s' "$1" ;;
    esac
}

#[pub]
# The unit or agent text for running <command> as service <name>.
# Usage: host_service_text <manager> <name> <description> <restart s> <stop s> <PATH> <command> [<arg>...]
host_service_text() {
    _hst_m="$1" _hst_name="$2" _hst_desc="$3" _hst_restart="$4" _hst_stop="$5" _hst_path="$6"
    shift 6
    [ $# -ge 1 ] || return 1
    case "$_hst_m" in
        systemd)
            printf '[Unit]\nDescription=%s\nAfter=network-online.target\nWants=network-online.target\n\n' "$_hst_desc"
            printf '[Service]\nType=simple\nEnvironment="PATH=%s"\nExecStart=' "$_hst_path"
            _hst_sep=""
            for _hst_a in "$@"; do printf '%s%s' "$_hst_sep" "$(_host_service_arg "$_hst_a")"; _hst_sep=" "; done
            printf '\nRestart=on-failure\nRestartSec=%s\nKillMode=mixed\nTimeoutStopSec=%s\nNice=10\n\n' "$_hst_restart" "$_hst_stop"
            printf '[Install]\nWantedBy=default.target\n' ;;
        launchd)
            printf '<?xml version="1.0" encoding="UTF-8"?>\n'
            printf '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
            printf '<plist version="1.0">\n<dict>\n'
            printf '  <key>Label</key>\n  <string>%s</string>\n' "$(_host_service_xml "$_hst_name")"
            printf '  <!-- %s -->\n' "$(_host_service_xml "$_hst_desc" | sed 's/--/- -/g')"
            printf '  <key>ProgramArguments</key>\n  <array>\n'
            for _hst_a in "$@"; do printf '    <string>%s</string>\n' "$(_host_service_xml "$_hst_a")"; done
            printf '  </array>\n'
            printf '  <key>EnvironmentVariables</key>\n  <dict>\n    <key>PATH</key>\n    <string>%s</string>\n  </dict>\n' \
                "$(_host_service_xml "$_hst_path")"
            printf '  <key>RunAtLoad</key>\n  <true/>\n'
            printf '  <key>KeepAlive</key>\n  <dict>\n    <key>SuccessfulExit</key>\n    <false/>\n  </dict>\n'
            printf '  <key>ThrottleInterval</key>\n  <integer>%s</integer>\n' "$_hst_restart"
            printf '  <key>ExitTimeOut</key>\n  <integer>%s</integer>\n' "$_hst_stop"
            printf '  <key>ProcessType</key>\n  <string>Background</string>\n'
            printf '  <key>Nice</key>\n  <integer>10</integer>\n'
            printf '</dict>\n</plist>\n' ;;
        *) return 1 ;;
    esac
}

# Runs a manager's command; on failure its output goes into HOST_SERVICE_WHY.
_host_service_run() {
    _hss_out="$(deps_run "$@" 2>&1)" && return 0
    HOST_SERVICE_WHY="$1 ${2:-}: ${_hss_out:-exit status $?}"
    return 1
}

#[pub]
# Loads the service from <file> and starts it. 1 with HOST_SERVICE_WHY where the
# manager refused.
# Usage: host_service_install <manager> <name> <file>
host_service_install() {
    HOST_SERVICE_WHY=""
    [ -f "$3" ] || { HOST_SERVICE_WHY="no file at $3"; return 1; }
    case "$1" in
        systemd)
            _host_service_run systemctl --user daemon-reload || return 1
            _host_service_run systemctl --user enable --now "$2.service" || return 1
            # Lingering is what keeps a user unit past logout. Not having it is
            # a service that stops at logout, not a failed install.
            deps_has loginctl && deps_run loginctl enable-linger "${USER:-$(id -un)}" >/dev/null 2>&1
            return 0 ;;
        launchd)
            _hsi_uid="$(id -u)"
            # An agent of the label already loaded is taken out first, as a
            # second bootstrap of one label is refused.
            deps_run launchctl bootout "gui/$_hsi_uid/$2" >/dev/null 2>&1
            _host_service_run launchctl bootstrap "gui/$_hsi_uid" "$3" || return 1
            return 0 ;;
        *) HOST_SERVICE_WHY="no service manager $1"; return 1 ;;
    esac
}

#[pub]
# Stops the service, unloads it and takes its file.
# Usage: host_service_remove <manager> <name> <file>
host_service_remove() {
    HOST_SERVICE_WHY=""
    case "$1" in
        systemd)
            deps_has systemctl && deps_run systemctl --user disable --now "$2.service" >/dev/null 2>&1
            rm -f "$3"
            deps_has systemctl && deps_run systemctl --user daemon-reload >/dev/null 2>&1
            return 0 ;;
        launchd)
            deps_has launchctl && deps_run launchctl bootout "gui/$(id -u)/$2" >/dev/null 2>&1
            rm -f "$3"
            return 0 ;;
        *) HOST_SERVICE_WHY="no service manager $1"; return 1 ;;
    esac
}

#[pub]
# One word: `running`, `stopped` or `not installed`.
# Usage: host_service_state <manager> <name> <file> -> "running"
host_service_state() {
    [ -f "$3" ] || { printf 'not installed\n'; return 0; }
    case "$1" in
        systemd)
            if deps_run systemctl --user is-active --quiet "$2.service" >/dev/null 2>&1; then printf 'running\n'
            else printf 'stopped\n'; fi ;;
        launchd)
            case "$(deps_run launchctl print "gui/$(id -u)/$2" 2>/dev/null)" in
                *"state = running"*) printf 'running\n' ;;
                *) printf 'stopped\n' ;;
            esac ;;
        *) return 1 ;;
    esac
}
