#!/usr/bin/env bash
# Tests for a command kept running as a user service, under systemd or launchd.
#
# Neither manager is run for real. Each is a program on PATH made here that
# keeps the state its manual says the real one keeps: which units are enabled
# and active, which agents are loaded into which domain and whether they run,
# and refuses what the real one refuses (a bootout of an agent that is not
# loaded, a bootstrap of a label already loaded, a domain that does not exist).
# A rule file makes one call fail with given words, so each failure half way
# can be reached.
#
# What can be checked against the formats themselves is: a written agent is
# validated against the property list grammar with xmllint, and a written unit
# with `systemd-analyze verify --user`. Where either tool is missing the test
# says it skipped, rather than passing on nothing.

use test deps

. "${BASH_SOURCE[0]%/*}/../libs/host/service.sh"

_S_DTD="${BASH_SOURCE[0]%/*}/fixtures/plist-1.0.dtd"

_s_setup() {
    R="$(mktemp -d)"; mkdir -p "$R/bin" "$R/units" "$R/st"
    : > "$R/st/calls"; : > "$R/st/rules"
    _S_PATH="$PATH"; PATH="$R/bin:$PATH"; export PATH
    HOST_ROOT="$R"
    _S_SLEPT=0; HOST_SLEEP=_s_sleep
    _s_launchctl; _s_systemctl; _s_loginctl
}

_s_sleep() { _S_SLEPT=$(( _S_SLEPT + 1 )); }

_s_end() {
    PATH="$_S_PATH"; export PATH
    deps_forget systemctl launchctl loginctl uname
    HOST_ROOT=""; HOST_SLEEP=sleep; rm -rf "$R"
}

_s_calls() { cat "$R/st/calls"; }

# Make the call of <tool> whose arguments match <glob> exit <status>, printing
# <words> on standard error. The first rule that matches wins.
_s_rule() { # <tool> <glob> <status> [<words>]
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >> "$R/st/rules"
}

# The head every fake shares: write the call down, then apply the rules.
_s_head() { # <tool>
    printf '#!/bin/sh\nS="%s"\nprintf "%%s %%s\\n" "%s" "$*" >> "$S/calls"\n' "$R/st" "$1"
    printf 'while IFS="\t" read -r t p s w; do\n'
    printf '    [ "$t" = "%s" ] || continue\n' "$1"
    printf '    case "$*" in $p) [ -n "$w" ] && printf "%%s\\n" "$w" >&2; exit "$s" ;; esac\n'
    printf 'done < "$S/rules"\n'
}

# A launchctl of the subcommands the module uses. `gui` in the state says a GUI
# login is there; `lag` holds how many more `print` calls an agent taken out
# still shows as loaded; `norun` keeps a loaded agent from running.
_s_launchctl() {
    { _s_head launchctl; cat <<'EOF'
case "$1" in
    print)
        case "$2" in
            gui/*/*|user/*/*)
                l="${2##*/}"
                [ -f "$S/loaded.$l" ] || { printf 'Could not find service "%s" in domain\n' "$l" >&2; exit 113; }
                if [ -f "$S/settle.$l" ]; then
                    n="$(cat "$S/settle.$l")"
                    if [ "$n" -le 0 ]; then rm -f "$S/settle.$l" "$S/loaded.$l" "$S/running.$l"; exit 113; fi
                    echo $(( n - 1 )) > "$S/settle.$l"
                fi
                exit 0 ;;
            gui/*) [ -f "$S/gui" ] || { printf 'Bad request.\n' >&2; exit 125; }; exit 0 ;;
            user/*) exit 0 ;;
        esac
        exit 64 ;;
    bootout)
        l="${2##*/}"
        [ -f "$S/loaded.$l" ] || { printf 'Boot-out failed: 3: No such process\n' >&2; exit 3; }
        if [ -f "$S/lag" ]; then cp "$S/lag" "$S/settle.$l"; else rm -f "$S/loaded.$l" "$S/running.$l"; fi
        exit 0 ;;
    bootstrap)
        case "$2" in gui/*) [ -f "$S/gui" ] || { printf 'Bootstrap failed: 125: Domain does not support specified action\n' >&2; exit 125; } ;; esac
        l="${3##*/}"; l="${l%.plist}"
        [ -f "$S/disabled.$l" ] && { printf 'Bootstrap failed: 5: Input/output error\n' >&2; exit 5; }
        [ -f "$S/loaded.$l" ] && { printf 'Bootstrap failed: 5: Input/output error\n' >&2; exit 5; }
        : > "$S/loaded.$l"; [ -f "$S/norun" ] || : > "$S/running.$l"
        exit 0 ;;
    enable) rm -f "$S/disabled.${2##*/}"; exit 0 ;;
    list)
        printf 'PID\tStatus\tLabel\n'
        for f in "$S"/loaded.*; do
            [ -f "$f" ] || continue
            l="${f##*/loaded.}"
            if [ -f "$S/running.$l" ]; then printf '4242\t0\t%s\n' "$l"; else printf -- '-\t1\t%s\n' "$l"; fi
        done
        exit 0 ;;
esac
exit 64
EOF
    } > "$R/bin/launchctl"
    chmod +x "$R/bin/launchctl"; deps_forget launchctl
}

# A systemctl --user of the subcommands the module uses. `nobus` in the state is
# a user manager that cannot be reached.
_s_systemctl() {
    { _s_head systemctl; cat <<'EOF'
[ -f "$S/nobus" ] && { printf 'Failed to connect to bus: No medium found\n' >&2; exit 1; }
[ "$1" = --user ] || exit 64
shift
case "$1" in
    show-environment) printf 'PATH=/usr/bin\n'; exit 0 ;;
    daemon-reload) exit 0 ;;
    enable) [ "$2" = --now ] && { : > "$S/active.$3"; : > "$S/enabled.$3"; exit 0; }; : > "$S/enabled.$2"; exit 0 ;;
    restart) : > "$S/active.$2"; exit 0 ;;
    disable)
        u="$2"; [ "$2" = --now ] && { u="$3"; rm -f "$S/active.$u"; }
        rm -f "$S/enabled.$u"; exit 0 ;;
    is-active)
        u="$3"; [ "$2" = --quiet ] || u="$2"
        if [ -f "$S/active.$u" ]; then printf 'active\n'; exit 0; fi
        printf 'inactive\n'; exit 3 ;;
esac
exit 64
EOF
    } > "$R/bin/systemctl"
    chmod +x "$R/bin/systemctl"; deps_forget systemctl
}

_s_loginctl() {
    { _s_head loginctl; printf '[ "$1" = enable-linger ] && : > "$S/linger"\nexit 0\n'; } > "$R/bin/loginctl"
    chmod +x "$R/bin/loginctl"; deps_forget loginctl
}

_s_uname() { # <word>
    printf '#!/bin/sh\nprintf "%%s\\n" "%s"\n' "$1" > "$R/bin/uname"; chmod +x "$R/bin/uname"; deps_forget uname
}

# Every value a caller hands over that a format treats specially, as the
# arguments of the command.
_s_args() {
    printf '%s\n' /bin/true 'x---y' 'a"b' "a'b" 'a&b' '<a>' '50%' '$HOME' 'a\b' 'a b' '' ';' '%Q'
}

#[test]
# A Linux machine with systemd running and its user manager answering is
# systemd. With systemctl installed and systemd not running it is none, status
# 1; with systemd running and no user manager to reach, status 2, since an
# install would have nothing to load into.
it_takes_systemd_only_where_its_user_manager_answers() {
    _s_setup
    _s_uname Linux
    host_service_manager >/dev/null; assert_eq "$?" "1"
    mkdir -p "$R/run/systemd/system"
    assert_eq "$(host_service_manager)" "systemd"
    : > "$R/st/nobus"
    assert_eq "$(host_service_manager)" ""
    host_service_manager >/dev/null; assert_eq "$?" "2"
    _s_end
}

#[test]
# macOS with launchctl is launchd, whether or not a systemctl is on PATH.
it_takes_launchd_on_macos() {
    _s_setup
    _s_uname Darwin; mkdir -p "$R/run/systemd/system"
    assert_eq "$(host_service_manager)" "launchd"
    _s_end
}

#[test]
# Where neither is there, nothing and status 1, never a guess.
it_says_none_where_no_manager_is_there() {
    _s_setup
    _s_uname FreeBSD; rm -f "$R/bin/systemctl"; deps_forget systemctl
    host_service_manager >/dev/null; assert_eq "$?" "1"
    _s_end
}

#[test]
# The unit restarts on failure after the given seconds and gives a stop the
# given seconds, signalling the main process first. A user manager has no
# network-online.target, so the unit names none.
it_writes_a_systemd_unit_that_restarts_and_waits_on_a_stop() {
    local t
    t="$(host_service_text systemd demo "a demo loop" 45 7200 /usr/bin:/bin /opt/x/run --loop)"
    assert_contains "$t" "Description=a demo loop"
    assert_contains "$t" 'ExecStart=/opt/x/run --loop'
    assert_contains "$t" "Restart=on-failure"
    assert_contains "$t" "RestartSec=45"
    assert_contains "$t" "KillMode=mixed"
    assert_contains "$t" "TimeoutStopSec=7200"
    assert_contains "$t" 'Environment="PATH=/usr/bin:/bin"'
    assert_contains "$t" "WantedBy=default.target"
    assert_not_contains "$t" "network-online"
}

#[test]
# Each argument reaches ExecStart as the one word it was: quoted with C escapes
# where it holds a blank, a quote, a backslash or nothing; `%` and `$` doubled
# so systemd expands neither; a lone `;` escaped so it ends no command.
it_writes_every_argument_as_systemd_reads_it_back() {
    local t args=() a
    while IFS= read -r a; do args+=("$a"); done < <(_s_args)
    args+=("$(printf 'a\nb')" "$(printf 'a\tb')")
    t="$(host_service_text systemd demo d 1 1 /bin ${args[@]+"${args[@]}"})"
    assert_contains "$t" 'ExecStart=/bin/true x---y "a\"b" "a'"'"'b" a&b <a> 50%% $$HOME "a\\b" "a b" "" \; %%Q "a\nb" "a\tb"'
    assert_eq "$(printf '%s\n' "$t" | grep -c '^ExecStart')" "1"
}

#[test]
# The description is one line however many it was given, with `%` doubled; the
# PATH is quoted with C escapes and `%` doubled, and `$` left alone, which
# Environment= does not expand. An empty PATH writes no Environment= at all.
it_writes_the_description_and_path_as_systemd_reads_them_back() {
    local t
    t="$(host_service_text systemd demo "$(printf 'a 50%%\nExecStartPre=/bin/false')" 1 1 '/a b:/c%d:/e\f:/g"h:$P' /bin/true)"
    assert_contains "$t" "Description=a 50%% ExecStartPre=/bin/false"
    assert_eq "$(printf '%s\n' "$t" | grep -c '^ExecStartPre')" "0" "a newline in the description made a line of its own"
    assert_contains "$t" 'Environment="PATH=/a b:/c%%d:/e\\f:/g\"h:$P"'
    t="$(host_service_text systemd demo "" 1 1 "" /bin/true)"
    assert_not_contains "$t" "Environment="
    assert_not_contains "$t" "Description="
}

#[test]
# systemd itself reads the unit with every special value in every field and
# finds nothing wrong with it.
it_writes_a_unit_systemd_verifies() {
    deps_has systemd-analyze || { skip "systemd-analyze is not on this machine"; return 0; }
    _s_setup
    local args=() a out
    while IFS= read -r a; do args+=("$a"); done < <(_s_args)
    mkdir -p "$R/run" && chmod 700 "$R/run"
    host_service_text systemd demo "x---y 50% %Q a\\b" 1 1 '/usr/bin:/bin:/a%Qb:/c\d' ${args[@]+"${args[@]}"} > "$R/units/demo.service"
    out="$(XDG_RUNTIME_DIR="$R/run" systemd-analyze verify --user "$R/units/demo.service" 2>&1 | grep -v 'system bus')"
    assert_empty "$out" "systemd-analyze objected to the unit"
    _s_end
}

#[test]
# The agent runs at load, is started again only after a failed exit, waits the
# given seconds between starts and gives a stop the given seconds; it carries
# no resource class beyond what macOS gives an agent that names none.
it_writes_a_launchd_agent_with_the_same_restart_and_stop() {
    local t
    t="$(host_service_text launchd demo "a demo loop" 45 7200 /usr/bin:/bin /opt/x/run --loop)"
    assert_contains "$t" "<key>Label</key>"
    assert_contains "$t" "<string>demo</string>"
    assert_contains "$t" "<string>/opt/x/run</string>"
    assert_contains "$t" "<string>--loop</string>"
    assert_contains "$t" "<key>RunAtLoad</key>"
    assert_contains "$t" "<key>SuccessfulExit</key>"
    assert_contains "$t" "<key>ThrottleInterval</key>"
    assert_contains "$t" "<integer>45</integer>"
    assert_contains "$t" "<key>ExitTimeOut</key>"
    assert_contains "$t" "<integer>7200</integer>"
    assert_contains "$t" "<string>/usr/bin:/bin</string>"
    assert_contains "$t" "<string>Standard</string>"
    assert_not_contains "$t" "Background"
}

#[test]
# Each value is XML text with `&`, `<` and `>` escaped, a newline kept, and the
# description a comment no run of hyphens can end early.
it_writes_every_value_as_a_property_list_reads_it_back() {
    local t args=() a
    while IFS= read -r a; do args+=("$a"); done < <(_s_args)
    args+=("$(printf 'a\nb')")
    t="$(host_service_text launchd demo "x---y-" 1 1 '/a b:<c>&d' ${args[@]+"${args[@]}"})"
    assert_contains "$t" "<!-- x- - -y-  -->"
    for a in 'x---y' 'a"b' "a'b" 'a&amp;b' '&lt;a&gt;' '50%' '$HOME' 'a\b' 'a b' '' ';' '%Q' "$(printf 'a\nb')" '/a b:&lt;c&gt;&amp;d'; do
        assert_contains "$t" "<string>$a</string>"
    done
}

#[test]
# The agent is valid against the property list grammar, with every special
# value in every field, the description among them.
it_writes_an_agent_the_property_list_grammar_accepts() {
    deps_has xmllint || { skip "xmllint is not on this machine"; return 0; }
    _s_setup
    local args=() a d
    while IFS= read -r a; do args+=("$a"); done < <(_s_args)
    for d in 'x---y' 'x--' '-' '--' 'a -- b' "$(printf 'a\n--b')" '<&>' ''; do
        host_service_text launchd demo "$d" 1 1 '/a:<b>&c' ${args[@]+"${args[@]}"} > "$R/units/demo.plist"
        assert_ok xmllint --noout --nonet --dtdvalid "$_S_DTD" "$R/units/demo.plist" 2>/dev/null
    done
    _s_end
}

#[test]
# What neither format can carry, or what names nothing, is refused with status
# 1 and a reason, and nothing is written: a name outside letters, digits, `.`,
# `_` and `-`; a time that is not a whole number; a stop of zero, which both
# managers take as waiting forever; a command that is not an absolute path; a
# control character other than a tab or a newline; a description ending in a
# backslash, which a unit reads as joining the next line.
it_refuses_what_no_manager_can_be_given() {
    local m out
    for m in systemd launchd; do
        out="$(host_service_text "$m" "a b" d 1 1 /bin /bin/true 2>&1)"; assert_eq "$?" "1" "name with a space, $m"
        assert_contains "$out" "name"
        assert_fails host_service_text "$m" "" d 1 1 /bin /bin/true
        assert_fails host_service_text "$m" "a/b" d 1 1 /bin /bin/true
        assert_fails host_service_text "$m" ".a" d 1 1 /bin /bin/true
        assert_fails host_service_text "$m" "-a" d 1 1 /bin /bin/true
        assert_fails host_service_text "$m" "a<b" d 1 1 /bin /bin/true
        assert_fails host_service_text "$m" demo d "" 1 /bin /bin/true
        assert_fails host_service_text "$m" demo d 1x 1 /bin /bin/true
        assert_fails host_service_text "$m" demo d 1 -1 /bin /bin/true
        assert_fails host_service_text "$m" demo d 1 0 /bin /bin/true
        assert_fails host_service_text "$m" demo d 1 1 /bin
        assert_fails host_service_text "$m" demo d 1 1 /bin ""
        assert_fails host_service_text "$m" demo d 1 1 /bin true
        assert_fails host_service_text "$m" demo d 1 1 /bin -/bin/true
        assert_fails host_service_text "$m" demo "$(printf 'a\001b')" 1 1 /bin /bin/true
        assert_fails host_service_text "$m" demo d 1 1 "$(printf '/a\rb')" /bin/true
        assert_fails host_service_text "$m" demo d 1 1 /bin /bin/true "$(printf 'a\033b')"
        assert_fails host_service_text "$m" demo 'a\' 1 1 /bin /bin/true
    done 2>/dev/null
    assert_fails host_service_text upstart demo d 1 1 /bin /bin/true 2>/dev/null
}

#[test]
# Writing the text from a call leaves none of its workings in the caller's
# shell.
it_leaves_nothing_behind_in_the_callers_shell() {
    host_service_text systemd demo d 1 1 /bin /bin/true a >/dev/null
    host_service_text launchd demo d 1 1 /bin /bin/true a >/dev/null
    assert_empty "$(set | grep '^_hs')"
}

#[test]
# Each manager's file is named for the service, in the directory given.
it_names_the_file_for_the_manager() {
    assert_eq "$(host_service_file systemd demo /u)" "/u/demo.service"
    assert_eq "$(host_service_file launchd demo /a)" "/a/demo.plist"
}

#[test]
# The file is put whole or not at all: the directory made, the mode 0644
# whatever the umask, and an old file replaced only once the new one is
# written.
it_puts_the_file_whole_with_its_directory_and_mode() {
    _s_setup
    local f="$R/deep/er/demo.service"
    ( umask 077; host_service_put "$f" new ); assert_eq "$?" "0"
    assert_eq "$(cat "$f")" "new"
    assert_eq "$(ls -l "$f" | cut -c1-10)" "-rw-r--r--"
    : > "$R/blocker"
    host_service_put "$R/blocker/demo.service" x 2>/dev/null; assert_eq "$?" "1"
    assert_ne "$HOST_SERVICE_WHY" ""
    assert_empty "$(ls "$R/deep/er" | grep -v '^demo.service$')" "a temporary file was left beside it"
    _s_end
}

#[test]
# Installing under systemd reloads, enables and restarts the unit, so a second
# install runs the new text rather than keeping the old process, and turns
# lingering on, saying so.
it_installs_under_systemd_and_a_second_install_restarts() {
    _s_setup
    printf 'x\n' > "$R/units/demo.service"
    host_service_install systemd demo "$R/units/demo.service"; assert_eq "$?" "0"
    host_service_install systemd demo "$R/units/demo.service"; assert_eq "$?" "0"
    assert_eq "$(_s_calls | grep -c 'systemctl --user restart demo.service')" "2"
    assert_contains "$(_s_calls)" "systemctl --user daemon-reload"
    assert_contains "$(_s_calls)" "systemctl --user enable demo.service"
    assert_contains "$(_s_calls)" "loginctl enable-linger"
    assert_contains "$HOST_SERVICE_NOTE" "lingering"
    assert_eq "$(host_service_state systemd demo "$R/units/demo.service")" "running"
    _s_end
}

#[test]
# A unit the manager will not start is a failed install with the manager's
# words, and is left disabled rather than enabled and dead.
it_disables_a_unit_whose_start_failed() {
    _s_setup
    printf 'x\n' > "$R/units/demo.service"
    _s_rule systemctl '--user restart *' 1 "Job for demo.service failed because the control process exited"
    host_service_install systemd demo "$R/units/demo.service"; assert_eq "$?" "1"
    assert_contains "$HOST_SERVICE_WHY" "control process exited"
    assert_contains "$(_s_calls)" "systemctl --user disable demo.service"
    [ -f "$R/st/enabled.demo.service" ]; assert_ne "$?" "0" "the unit is still enabled"
    _s_end
}

#[test]
# Lingering refused is still an installed service, one that stops at logout,
# and the note says that.
it_says_when_lingering_could_not_be_had() {
    _s_setup
    printf 'x\n' > "$R/units/demo.service"
    _s_rule loginctl 'enable-linger*' 1 "Access denied"
    host_service_install systemd demo "$R/units/demo.service"; assert_eq "$?" "0"
    assert_contains "$HOST_SERVICE_NOTE" "Access denied"
    _s_end
}

#[test]
# Removing under systemd disables and stops the unit, takes the file and
# reloads; a manager that refuses the stop leaves the file and says why.
it_removes_under_systemd_and_fails_where_the_manager_refused() {
    _s_setup
    printf 'x\n' > "$R/units/demo.service"
    host_service_install systemd demo "$R/units/demo.service"
    host_service_remove systemd demo "$R/units/demo.service"; assert_eq "$?" "0"
    assert_contains "$(_s_calls)" "systemctl --user disable --now demo.service"
    [ -e "$R/units/demo.service" ]; assert_ne "$?" "0" "the unit file is still there"
    assert_eq "$(host_service_state systemd demo "$R/units/demo.service")" "not installed"
    printf 'x\n' > "$R/units/demo.service"
    _s_rule systemctl '--user disable*' 1 "Failed to disable unit: Access denied"
    host_service_remove systemd demo "$R/units/demo.service"; assert_eq "$?" "1"
    assert_contains "$HOST_SERVICE_WHY" "Access denied"
    [ -e "$R/units/demo.service" ]; assert_eq "$?" "0" "the file went though the unit was not stopped"
    _s_end
}

#[test]
# Removing what is not installed is nothing to do, and succeeds.
it_removes_what_is_not_there_as_a_success() {
    _s_setup
    host_service_remove systemd demo "$R/units/demo.service"; assert_eq "$?" "0"
    host_service_remove launchd demo "$R/units/demo.plist"; assert_eq "$?" "0"
    assert_not_contains "$(_s_calls)" "disable"
    assert_not_contains "$(_s_calls)" "bootout"
    _s_end
}

#[test]
# Installing under launchd enables the label, so one disabled earlier can be
# loaded, and loads the file into the GUI login where there is one.
it_installs_under_launchd_into_the_gui_login() {
    _s_setup
    : > "$R/st/gui"; : > "$R/st/disabled.demo"
    printf 'x\n' > "$R/units/demo.plist"
    local uid; uid="$(id -u)"
    host_service_install launchd demo "$R/units/demo.plist"; assert_eq "$?" "0"
    assert_contains "$(_s_calls)" "launchctl enable gui/$uid/demo"
    assert_contains "$(_s_calls)" "launchctl bootstrap gui/$uid $R/units/demo.plist"
    assert_eq "$(host_service_state launchd demo "$R/units/demo.plist")" "running"
    _s_end
}

#[test]
# With no GUI login, as over ssh, the agent goes into the user's own domain.
it_installs_under_launchd_into_the_user_domain_without_a_gui_login() {
    _s_setup
    printf 'x\n' > "$R/units/demo.plist"
    local uid; uid="$(id -u)"
    host_service_install launchd demo "$R/units/demo.plist"; assert_eq "$?" "0"
    assert_contains "$(_s_calls)" "launchctl bootstrap user/$uid $R/units/demo.plist"
    assert_not_contains "$(_s_calls)" "bootstrap gui/"
    _s_end
}

#[test]
# A second install takes the loaded agent out and waits until launchd no
# longer has it before loading the new one, which launchd would refuse while
# the old one is still there.
it_reinstalls_under_launchd_once_the_old_agent_is_gone() {
    _s_setup
    : > "$R/st/gui"; printf 'x\n' > "$R/units/demo.plist"
    host_service_install launchd demo "$R/units/demo.plist"; assert_eq "$?" "0"
    printf '2\n' > "$R/st/lag"
    host_service_install launchd demo "$R/units/demo.plist"; assert_eq "$?" "0" "$HOST_SERVICE_WHY"
    assert_contains "$(_s_calls)" "launchctl bootout gui/$(id -u)/demo"
    assert_ne "$_S_SLEPT" "0" "nothing was waited for"
    assert_eq "$(host_service_state launchd demo "$R/units/demo.plist")" "running"
    _s_end
}

#[test]
# An old agent that never goes is a failed install, and nothing is loaded over
# it.
it_fails_a_reinstall_whose_old_agent_never_goes() {
    _s_setup
    : > "$R/st/gui"; printf 'x\n' > "$R/units/demo.plist"
    host_service_install launchd demo "$R/units/demo.plist"
    printf '1000\n' > "$R/st/lag"
    host_service_install launchd demo "$R/units/demo.plist"; assert_eq "$?" "1"
    assert_contains "$HOST_SERVICE_WHY" "still loaded"
    assert_eq "$(_s_calls | grep -c 'launchctl bootstrap')" "1"
    _s_end
}

#[test]
# A manager that refuses the load is a failure with its words in
# HOST_SERVICE_WHY, which says which call it was and that the agent loaded
# before was taken out.
it_fails_an_install_the_manager_refused_and_says_why() {
    _s_setup
    : > "$R/st/gui"; printf 'x\n' > "$R/units/demo.plist"
    host_service_install launchd demo "$R/units/demo.plist"
    _s_rule launchctl 'bootstrap *' 5 "Bootstrap failed: 5: Input/output error"
    host_service_install launchd demo "$R/units/demo.plist"; assert_eq "$?" "1"
    assert_contains "$HOST_SERVICE_WHY" "bootstrap"
    assert_contains "$HOST_SERVICE_WHY" "Input/output error"
    assert_contains "$HOST_SERVICE_WHY" "taken out"
    _s_end
}

#[test]
# Removing under launchd takes the loaded agent out and the file; a bootout
# refused leaves the file and says why.
it_removes_under_launchd_and_fails_where_the_manager_refused() {
    _s_setup
    : > "$R/st/gui"; printf 'x\n' > "$R/units/demo.plist"
    host_service_install launchd demo "$R/units/demo.plist"
    host_service_remove launchd demo "$R/units/demo.plist"; assert_eq "$?" "0"
    assert_contains "$(_s_calls)" "launchctl bootout gui/$(id -u)/demo"
    [ -e "$R/units/demo.plist" ]; assert_ne "$?" "0" "the agent file is still there"
    printf 'x\n' > "$R/units/demo.plist"
    host_service_install launchd demo "$R/units/demo.plist"
    _s_rule launchctl 'bootout *' 1 "Boot-out failed: 1: Operation not permitted"
    host_service_remove launchd demo "$R/units/demo.plist"; assert_eq "$?" "1"
    assert_contains "$HOST_SERVICE_WHY" "Operation not permitted"
    [ -e "$R/units/demo.plist" ]; assert_eq "$?" "0" "the file went though the agent was not taken out"
    _s_end
}

#[test]
# One word for the state: not installed with no file, else running or stopped
# by what the manager says, and unknown, status 1, where it cannot be asked.
it_says_running_stopped_unknown_or_not_installed() {
    _s_setup
    assert_eq "$(host_service_state systemd demo "$R/units/demo.service")" "not installed"
    printf 'x\n' > "$R/units/demo.service"; printf 'x\n' > "$R/units/demo.plist"
    assert_eq "$(host_service_state systemd demo "$R/units/demo.service")" "stopped"
    : > "$R/st/active.demo.service"
    assert_eq "$(host_service_state systemd demo "$R/units/demo.service")" "running"
    : > "$R/st/nobus"
    assert_eq "$(host_service_state systemd demo "$R/units/demo.service")" "unknown"
    host_service_state systemd demo "$R/units/demo.service" >/dev/null; assert_eq "$?" "1"
    assert_eq "$(host_service_state launchd demo "$R/units/demo.plist")" "stopped"
    : > "$R/st/loaded.demo"
    assert_eq "$(host_service_state launchd demo "$R/units/demo.plist")" "stopped"
    : > "$R/st/running.demo"
    assert_eq "$(host_service_state launchd demo "$R/units/demo.plist")" "running"
    _s_rule launchctl 'list*' 1 "Could not connect"
    assert_eq "$(host_service_state launchd demo "$R/units/demo.plist")" "unknown"
    _s_end
}

#[test]
# The per-user directory each manager reads.
it_names_the_directory_each_manager_reads() {
    assert_eq "$(HOME=/h XDG_CONFIG_HOME="" host_service_dir systemd)" "/h/.config/systemd/user"
    assert_eq "$(HOME=/h XDG_CONFIG_HOME=/c host_service_dir systemd)" "/c/systemd/user"
    assert_eq "$(HOME=/h host_service_dir launchd)" "/h/Library/LaunchAgents"
}
