#!/usr/bin/env bash
# Tests for a command kept running as a user service, under systemd or launchd.
#
# The managers are programs on PATH made here that write down how they were
# called, so what is pinned is the text of the unit and of the agent, the calls
# each manager is given, and which manager a machine is taken to have. Neither
# manager is run for real.

use test deps

. "${BASH_SOURCE[0]%/*}/../libs/host/service.sh"

_s_setup() {
    R="$(mktemp -d)"; mkdir -p "$R/bin" "$R/units"
    CALLS="$R/calls"; : > "$CALLS"
    _S_PATH="$PATH"; PATH="$R/bin:$PATH"; export PATH
    HOST_ROOT="$R"
}

# A fake of <tool> that writes its arguments down and exits <status>, printing <out>.
_s_fake() { # <tool> <status> [<out>]
    printf '#!/bin/sh\nprintf "%%s %%s\\n" "%s" "$*" >> "%s"\n%s\nexit %s\n' \
        "$1" "$CALLS" "${3:+printf '%s\n' '$3'}" "$2" > "$R/bin/$1"
    chmod +x "$R/bin/$1"
    deps_forget "$1"
}

_s_end() { PATH="$_S_PATH"; export PATH; deps_forget systemctl launchctl loginctl uname; HOST_ROOT=""; rm -rf "$R"; }

#[test]
# A Linux machine with systemd running is systemd; with systemctl installed and
# systemd not running it is none, since nothing would start the unit.
it_takes_systemd_only_where_it_runs() {
    _s_setup
    _s_fake uname 0 Linux; _s_fake systemctl 0
    assert_eq "$(host_service_manager)" ""
    mkdir -p "$R/run/systemd/system"
    assert_eq "$(host_service_manager)" "systemd"
    _s_end
}

#[test]
# macOS with launchctl is launchd, whether or not a systemctl is on PATH.
it_takes_launchd_on_macos() {
    _s_setup
    _s_fake uname 0 Darwin; _s_fake launchctl 0; _s_fake systemctl 0
    mkdir -p "$R/run/systemd/system"
    assert_eq "$(host_service_manager)" "launchd"
    _s_end
}

#[test]
# Where neither is there, nothing and status 1, never a guess.
it_says_none_where_no_manager_is_there() {
    _s_setup
    _s_fake uname 0 FreeBSD
    host_service_manager >/dev/null; assert_eq "$?" "1"
    _s_end
}

#[test]
# The unit restarts on failure after the given seconds and gives a stop the
# given seconds, signalling the main process first, so a job finishing its
# current step is not killed with it.
it_writes_a_systemd_unit_that_restarts_and_waits_on_a_stop() {
    local t
    t="$(host_service_text systemd demo "a demo loop" 45 7200 /usr/bin:/bin /opt/x/run "a b" --loop)"
    assert_contains "$t" "Description=a demo loop"
    assert_contains "$t" 'ExecStart=/opt/x/run "a b" --loop'
    assert_contains "$t" "Restart=on-failure"
    assert_contains "$t" "RestartSec=45"
    assert_contains "$t" "KillMode=mixed"
    assert_contains "$t" "TimeoutStopSec=7200"
    assert_contains "$t" 'Environment="PATH=/usr/bin:/bin"'
    assert_contains "$t" "WantedBy=default.target"
}

#[test]
# The agent runs at load, is started again only after a failed exit, waits the
# given seconds between starts and gives a stop the given seconds; each argument
# is one string, escaped.
it_writes_a_launchd_agent_with_the_same_restart_and_stop() {
    local t
    t="$(host_service_text launchd demo "a demo loop" 45 7200 /usr/bin:/bin /opt/x/run "a<b" --loop)"
    assert_contains "$t" "<key>Label</key>"
    assert_contains "$t" "<string>demo</string>"
    assert_contains "$t" "<string>/opt/x/run</string>"
    assert_contains "$t" "<string>a&lt;b</string>"
    assert_contains "$t" "<string>--loop</string>"
    assert_contains "$t" "<key>RunAtLoad</key>"
    assert_contains "$t" "<key>SuccessfulExit</key>"
    assert_contains "$t" "<key>ThrottleInterval</key>"
    assert_contains "$t" "<integer>45</integer>"
    assert_contains "$t" "<key>ExitTimeOut</key>"
    assert_contains "$t" "<integer>7200</integer>"
    assert_contains "$t" "<string>/usr/bin:/bin</string>"
    # Well formed, where a checker is at hand.
    if command -v plutil >/dev/null 2>&1; then
        printf '%s\n' "$t" > "${TMPDIR:-/tmp}/host-service-test.plist"
        assert_ok plutil -lint "${TMPDIR:-/tmp}/host-service-test.plist"
    elif command -v xmllint >/dev/null 2>&1; then
        assert_ok sh -c 'printf "%s\n" "$1" | xmllint --noout -' x "$t"
    fi
}

#[test]
# Each manager's file is named for the service, in the directory given.
it_names_the_file_for_the_manager() {
    assert_eq "$(host_service_file systemd demo /u)" "/u/demo.service"
    assert_eq "$(host_service_file launchd demo /a)" "/a/demo.plist"
}

#[test]
# Installing under systemd reloads, enables and starts the unit, and asks for
# lingering so it outlives the login; removing disables it and takes the file.
it_installs_and_removes_under_systemd() {
    _s_setup
    _s_fake systemctl 0; _s_fake loginctl 0
    printf 'x\n' > "$R/units/demo.service"
    host_service_install systemd demo "$R/units/demo.service"; assert_eq "$?" "0"
    assert_contains "$(cat "$CALLS")" "systemctl --user daemon-reload"
    assert_contains "$(cat "$CALLS")" "systemctl --user enable --now demo.service"
    assert_contains "$(cat "$CALLS")" "loginctl enable-linger"
    host_service_remove systemd demo "$R/units/demo.service"; assert_eq "$?" "0"
    assert_contains "$(cat "$CALLS")" "systemctl --user disable --now demo.service"
    [[ -e "$R/units/demo.service" ]]; assert_ne "$?" "0" "the unit file is still there"
    _s_end
}

#[test]
# Installing under launchd takes out an agent of that label first and loads the
# file into the user's session; removing takes it out and takes the file.
it_installs_and_removes_under_launchd() {
    _s_setup
    _s_fake launchctl 0
    printf 'x\n' > "$R/units/demo.plist"
    host_service_install launchd demo "$R/units/demo.plist"; assert_eq "$?" "0"
    local uid; uid="$(id -u)"
    assert_contains "$(cat "$CALLS")" "launchctl bootout gui/$uid/demo"
    assert_contains "$(cat "$CALLS")" "launchctl bootstrap gui/$uid $R/units/demo.plist"
    host_service_remove launchd demo "$R/units/demo.plist"; assert_eq "$?" "0"
    [[ -e "$R/units/demo.plist" ]]; assert_ne "$?" "0" "the agent file is still there"
    _s_end
}

#[test]
# A manager that refuses the load is a failure with its words in
# HOST_SERVICE_WHY, not a success.
it_fails_an_install_the_manager_refused_and_says_why() {
    _s_setup
    _s_fake launchctl 5 "Bootstrap failed: 5: Input/output error"
    printf 'x\n' > "$R/units/demo.plist"
    host_service_install launchd demo "$R/units/demo.plist"; assert_eq "$?" "1"
    assert_contains "$HOST_SERVICE_WHY" "Input/output error"
    _s_end
}

#[test]
# One word for the state: not installed with no file, else running or stopped
# by what the manager says of it.
it_says_running_stopped_or_not_installed() {
    _s_setup
    assert_eq "$(host_service_state systemd demo "$R/units/demo.service")" "not installed"
    printf 'x\n' > "$R/units/demo.service"; printf 'x\n' > "$R/units/demo.plist"
    _s_fake systemctl 0
    assert_eq "$(host_service_state systemd demo "$R/units/demo.service")" "running"
    _s_fake systemctl 3
    assert_eq "$(host_service_state systemd demo "$R/units/demo.service")" "stopped"
    _s_fake launchctl 0 "	state = running"
    assert_eq "$(host_service_state launchd demo "$R/units/demo.plist")" "running"
    _s_fake launchctl 0 "	state = not running"
    assert_eq "$(host_service_state launchd demo "$R/units/demo.plist")" "stopped"
    _s_end
}

#[test]
# The per-user directory each manager reads.
it_names_the_directory_each_manager_reads() {
    assert_eq "$(HOME=/h XDG_CONFIG_HOME="" host_service_dir systemd)" "/h/.config/systemd/user"
    assert_eq "$(HOME=/h XDG_CONFIG_HOME=/c host_service_dir systemd)" "/c/systemd/user"
    assert_eq "$(HOME=/h host_service_dir launchd)" "/h/Library/LaunchAgents"
}
