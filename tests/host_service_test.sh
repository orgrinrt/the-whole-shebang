#!/usr/bin/env bash
# Tests for a command kept running as a user service, under systemd or launchd.
#
# Neither manager is run for real. Each is a program on PATH made here that
# keeps the state its manual says the real one keeps, and refuses what the real
# one refuses by its manual:
#   systemctl enables only a unit on the user unit path; restarts a `Type=exec`
#   unit whose program is missing as a failure (a `Type=simple` one as a
#   success); answers nothing with no user manager.
#   launchctl reads the label from the agent and refuses a file that is not an
#   agent; keeps each domain's agents apart; refuses a bootout of an agent not
#   loaded, a bootstrap of a label already loaded or disabled, and an agent
#   into the user domain that is not limited to the Background session; lists
#   only the domain of the caller, the GUI login where there is one.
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
    R="$(mktemp -d)"; U="$R/cfg/systemd/user"
    mkdir -p "$R/bin" "$R/agents" "$R/st" "$U"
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

# The line number of the first call holding <words>, or nothing.
_s_at() { grep -n -F -- "$1" "$R/st/calls" | head -n 1 | cut -d: -f1; }

# A real unit or agent for service demo running <command>, in the directory its
# manager reads.
_s_unit() { host_service_text systemd demo d 1 1 /usr/bin:/bin "${1:-/bin/sh}" > "$U/demo.service"; }
_s_agent() { host_service_text launchd demo d 1 1 /usr/bin:/bin "${1:-/bin/sh}" > "$R/agents/demo.plist"; }

# Make the call of <tool> whose arguments match <glob> exit <status>, printing
# <words> on standard error. The first rule that matches wins.
_s_rule() { # <tool> <glob> <status> [<words>]
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >> "$R/st/rules"
}

# The head every fake shares: write the call down, then apply the rules.
_s_head() { # <tool>
    printf '#!/bin/sh\nS="%s"\nU="%s"\nprintf "%%s %%s\\n" "%s" "$*" >> "$S/calls"\n' "$R/st" "$U" "$1"
    printf 'while IFS="\t" read -r t p s w; do\n'
    printf '    [ "$t" = "%s" ] || continue\n' "$1"
    printf '    case "$*" in $p) [ -n "$w" ] && printf "%%s\\n" "$w" >&2; exit "$s" ;; esac\n'
    printf 'done < "$S/rules"\n'
}

# State: `gui` says a GUI login is there; `loaded.<gui|user>.<label>` an agent
# loaded in that domain, `running.<...>` that it runs; `lag` how many more
# `print` calls an agent taken out still shows as loaded; `disabled.<label>`.
_s_launchctl() {
    { _s_head launchctl; cat <<'EOF'
key() { k="${1%%/*}.${1##*/}"; }
case "$1" in
    print)
        case "$2" in
            */*/*)
                key "$2"
                [ -f "$S/loaded.$k" ] || { printf 'Could not find service "%s" in domain\n' "${2##*/}" >&2; exit 113; }
                if [ -f "$S/settle.$k" ]; then
                    n="$(cat "$S/settle.$k")"
                    if [ "$n" -le 0 ]; then rm -f "$S/settle.$k" "$S/loaded.$k" "$S/running.$k"; exit 113; fi
                    echo $(( n - 1 )) > "$S/settle.$k"
                fi
                exit 0 ;;
            gui/*) [ -f "$S/gui" ] || { printf 'Bad request.\n' >&2; exit 125; }; exit 0 ;;
            user/*) exit 0 ;;
        esac
        exit 64 ;;
    bootout)
        key "$2"
        [ -f "$S/loaded.$k" ] || { printf 'Boot-out failed: 3: No such process\n' >&2; exit 3; }
        if [ -f "$S/lag" ]; then cp "$S/lag" "$S/settle.$k"; else rm -f "$S/loaded.$k" "$S/running.$k"; fi
        exit 0 ;;
    bootstrap)
        grep -q '<plist' "$3" 2>/dev/null || { printf 'Bootstrap failed: 5: Input/output error\n' >&2; exit 5; }
        l="$(sed -n '/<key>Label<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$3")"
        [ -n "$l" ] || { printf 'Bootstrap failed: 5: Input/output error\n' >&2; exit 5; }
        case "$2" in
            gui/*) [ -f "$S/gui" ] || { printf 'Bootstrap failed: 125: Domain does not support specified action\n' >&2; exit 125; } ;;
            user/*) grep -q '<string>Background</string>' "$3" || { printf 'Bootstrap failed: 5: Input/output error\n' >&2; exit 5; } ;;
        esac
        key "$2/$l"
        [ -f "$S/disabled.$l" ] && { printf 'Bootstrap failed: 5: Input/output error\n' >&2; exit 5; }
        [ -f "$S/loaded.$k" ] && { printf 'Bootstrap failed: 5: Input/output error\n' >&2; exit 5; }
        : > "$S/loaded.$k"; [ -f "$S/norun" ] || : > "$S/running.$k"
        exit 0 ;;
    enable) rm -f "$S/disabled.${2##*/}"; exit 0 ;;
    list)
        c=user; [ -f "$S/gui" ] && c=gui
        printf 'PID\tStatus\tLabel\n'
        for f in "$S"/loaded.$c.*; do
            [ -f "$f" ] || continue
            k="${f##*/loaded.}"; l="${k#*.}"
            if [ -f "$S/running.$k" ]; then printf '4242\t0\t%s\n' "$l"; else printf -- '-\t1\t%s\n' "$l"; fi
        done
        exit 0 ;;
esac
exit 64
EOF
    } > "$R/bin/launchctl"
    chmod +x "$R/bin/launchctl"; deps_forget launchctl
}

# State: `nobus` is a user manager that cannot be reached; `enabled.<unit>`,
# `active.<unit>`. Units are read from the user unit path U.
_s_systemctl() {
    { _s_head systemctl; cat <<'EOF'
[ -f "$S/nobus" ] && { printf 'Failed to connect to bus: No medium found\n' >&2; exit 1; }
[ "$1" = --user ] || exit 64
shift
case "$1" in
    show-environment) printf 'PATH=/usr/bin\n'; exit 0 ;;
    daemon-reload) exit 0 ;;
    enable)
        u="$2"; [ "$2" = --now ] && u="$3"
        [ -f "$U/$u" ] || { printf 'Failed to enable unit: Unit file %s does not exist.\n' "$u" >&2; exit 1; }
        : > "$S/enabled.$u"; [ "$2" = --now ] && : > "$S/active.$u"; exit 0 ;;
    restart)
        [ -f "$U/$2" ] || { printf 'Failed to restart %s: Unit %s not found.\n' "$2" "$2" >&2; exit 5; }
        x="$(sed -n 's/^ExecStart=//p' "$U/$2" | head -n 1)"
        case "$x" in \"*) x="${x#\"}"; x="${x%%\"*}" ;; *) x="${x%% *}" ;; esac
        x="$(printf '%s' "$x" | sed 's/%%/%/g')"
        if [ ! -x "$x" ] && grep -q '^Type=exec' "$U/$2"; then
            # The failed start is an unclean exit, so Restart=on-failure
            # tries it again every RestartSec until the unit is stopped.
            grep -q '^Restart=on-failure' "$U/$2" && : > "$S/retry.$2"
            printf 'Job for %s failed because the control process exited with error code.\n' "$2" >&2; exit 1
        fi
        : > "$S/active.$2"; exit 0 ;;
    disable)
        u="$2"; [ "$2" = --now ] && { u="$3"; rm -f "$S/active.$u" "$S/retry.$u"; }
        rm -f "$S/enabled.$u"; exit 0 ;;
    is-active)
        u="$3"; [ "$2" = --quiet ] || u="$2"
        if [ -f "$S/active.$u" ]; then printf 'active\n'; exit 0; fi
        if [ -f "$S/retry.$u" ]; then printf 'activating\n'; exit 3; fi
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
# given seconds, signalling the main process first. It is `Type=exec`, so a
# program that cannot be started is a failed start rather than a success. A
# user manager has no network-online.target, so the unit names none.
it_writes_a_systemd_unit_that_restarts_and_waits_on_a_stop() {
    local t
    t="$(host_service_text systemd demo "a demo loop" 45 7200 /usr/bin:/bin /opt/x/run --loop)"
    assert_contains "$t" "Description=a demo loop"
    assert_contains "$t" "Type=exec"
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
# so systemd expands neither; a lone `;` escaped so it ends no command. The
# program itself is never variable-expanded, so a `$` in it stays single.
it_writes_every_argument_as_systemd_reads_it_back() {
    local t args=() a
    while IFS= read -r a; do args+=("$a"); done < <(_s_args)
    args+=("$(printf 'a\nb')" "$(printf 'a\tb')")
    t="$(host_service_text systemd demo d 1 1 /bin ${args[@]+"${args[@]}"})"
    assert_contains "$t" 'ExecStart=/bin/true x---y "a\"b" "a'"'"'b" a&b <a> 50%% $$HOME "a\\b" "a b" "" \; %%Q "a\nb" "a\tb"'
    assert_eq "$(printf '%s\n' "$t" | grep -c '^ExecStart')" "1"
    t="$(host_service_text systemd demo d 1 1 /bin '/o p/d$x/50%/run' '$y')"
    assert_contains "$t" 'ExecStart="/o p/d$x/50%%/run" $$y'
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
# systemd itself reads the unit with every special value in every field, a
# program whose path holds `$`, `%` and a blank, and arguments holding a
# newline and a tab, and finds nothing wrong with it.
it_writes_a_unit_systemd_verifies() {
    deps_has systemd-analyze || { skip "systemd-analyze is not on this machine"; return 0; }
    _s_setup
    local args=() a out p
    while IFS= read -r a; do args+=("$a"); done < <(_s_args)
    args+=("$(printf 'a\nb')" "$(printf 'a\tb')")
    mkdir -p "$R/run" && chmod 700 "$R/run"
    host_service_text systemd demo "x---y 50% %Q a\\b é $(printf '\357\267\260 \364\217\277\275')" 1 1 '/usr/bin:/bin:/a%Qb:/c\d' ${args[@]+"${args[@]}"} > "$U/demo.service"
    out="$(XDG_RUNTIME_DIR="$R/run" systemd-analyze verify --user "$U/demo.service" 2>&1 | grep -v 'system bus')"
    assert_empty "$out" "systemd-analyze objected to the unit"
    p="$R/o p/d\$x/50%"; mkdir -p "$p"; printf '#!/bin/sh\n' > "$p/run"; chmod +x "$p/run"
    host_service_text systemd demo d 1 1 /usr/bin "$p/run" '$y' > "$U/demo.service"
    out="$(XDG_RUNTIME_DIR="$R/run" systemd-analyze verify --user "$U/demo.service" 2>&1 | grep -v 'system bus')"
    assert_empty "$out" "systemd-analyze objected to the program's path"
    _s_end
}

#[test]
# The agent runs at load, is started again only after a failed exit, waits the
# given seconds between starts and gives a stop the given seconds. It is
# limited to the Background session, which loads without a GUI login, and
# carries no resource class beyond what macOS gives an agent that names none.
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
    assert_contains "$t" "<key>LimitLoadToSessionType</key>"
    assert_contains "$t" "<string>Background</string>"
    assert_contains "$t" "<string>Standard</string>"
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
    args+=("$(printf 'a\nb')" "$(printf 'a\tb')" 'é' "$(printf '\357\267\260 \364\217\277\275')")
    for d in 'x---y' 'x--' '-' '--' 'a -- b' "$(printf 'a\n--b')" '<&>' 'é' ''; do
        host_service_text launchd demo "$d" 1 1 '/a:<b>&c' ${args[@]+"${args[@]}"} > "$R/agents/demo.plist"
        assert_ok xmllint --noout --nonet --dtdvalid "$_S_DTD" "$R/agents/demo.plist" 2>/dev/null
    done
    _s_end
}

#[test]
# What neither format can carry, or what names nothing, is refused with status
# 1 and a reason, and nothing is written: a name outside letters, digits, `.`,
# `_` and `-`; a time that is not a whole number; a stop of zero, which both
# managers take as waiting forever; a command that is not an absolute path; a
# control character other than a tab or a newline; a description ending in a
# backslash, which a unit reads as joining the next line; bytes that are not
# UTF-8 in any field, which both managers refuse.
it_refuses_what_no_manager_can_be_given() {
    local m out bad
    bad="$(printf 'caf\351')"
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
        out="$(host_service_text "$m" demo "$bad" 1 1 /bin /bin/true 2>&1)"; assert_eq "$?" "1" "a description not UTF-8, $m"
        assert_contains "$out" "UTF-8"
        assert_fails host_service_text "$m" demo d 1 1 "/bin:$bad" /bin/true
        assert_fails host_service_text "$m" demo d 1 1 /bin "/opt/$bad"
        assert_fails host_service_text "$m" demo d 1 1 /bin /bin/true a "$bad"
    done 2>/dev/null
    assert_fails host_service_text upstart demo d 1 1 /bin /bin/true 2>/dev/null
}

#[test]
# Bytes that iconv passes and that are still no character a manager takes are
# refused in every field under both managers: a code point past U+10FFFF,
# which XML and systemd both refuse, and the Unicode noncharacters (U+FDD0 to
# U+FDEF and the last two code points of each plane), which systemd refuses.
# The characters on either side of each range are taken.
it_refuses_what_is_no_character_at_all() {
    local m v bad
    for m in systemd launchd; do
        for v in '\364\220\200\200' '\365\200\200\200' '\367\277\277\277' '\357\277\276' '\357\277\277' \
                 '\357\267\220' '\357\267\257' '\360\237\277\276' '\363\257\277\277' '\364\217\277\276' '\364\217\277\277'; do
            bad="$(printf "a${v}b")"
            assert_fails host_service_text "$m" demo "$bad" 1 1 /bin /bin/true
            assert_fails host_service_text "$m" demo d 1 1 "/bin:$bad" /bin/true
            assert_fails host_service_text "$m" demo d 1 1 /bin "/opt/$bad"
            assert_fails host_service_text "$m" demo d 1 1 /bin /bin/true "$bad"
        done 2>/dev/null
        for v in '\357\267\217' '\357\267\260' '\357\277\275' '\360\237\277\275' '\364\217\277\275' '\302\205'; do
            assert_ok host_service_text "$m" demo "$(printf "a${v}b")" 1 1 /bin /bin/true "$(printf "a${v}b")" >/dev/null
        done
    done
}

#[test]
# Writing the text from a call leaves none of its workings in the caller's
# shell: no variable is set by it that was not set before, beside the two the
# module documents.
it_leaves_nothing_behind_in_the_callers_shell() {
    local before="" after=""
    before="$(compgen -v | sort)"
    host_service_text systemd demo "d%" 1 1 /bin /bin/true 'a b' >/dev/null
    host_service_text launchd demo "d--" 1 1 /bin /bin/true 'a<b' >/dev/null
    after="$(compgen -v | sort)"
    assert_eq "$(printf '%s\n' "$after" | grep -v -x -F "$before" | grep -v -x -e HOST_SERVICE_WHY -e HOST_SERVICE_NOTE)" ""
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
    assert_empty "$(ls -A "$R/deep/er" | grep -v '^demo.service$')" "a temporary file was left beside it"
    _s_end
}

#[test]
# Installing under systemd reloads, then enables, then restarts the unit, in
# that order, so a second install runs the new text rather than keeping the old
# process, and turns lingering on, saying so.
it_installs_under_systemd_and_a_second_install_restarts() {
    _s_setup
    _s_unit
    host_service_install systemd demo "$U/demo.service"; assert_eq "$?" "0" "$HOST_SERVICE_WHY"
    host_service_install systemd demo "$U/demo.service"; assert_eq "$?" "0"
    assert_eq "$(_s_calls | grep -c 'systemctl --user restart demo.service')" "2"
    local r e s
    r="$(_s_at 'systemctl --user daemon-reload')"; e="$(_s_at 'systemctl --user enable demo.service')"
    s="$(_s_at 'systemctl --user restart demo.service')"
    assert_ne "$r" "" "no daemon-reload"
    assert_ok test "${r:-0}" -lt "${e:-0}"
    assert_ok test "${e:-0}" -lt "${s:-0}"
    assert_contains "$(_s_calls)" "loginctl enable-linger"
    assert_contains "$HOST_SERVICE_NOTE" "lingering"
    assert_eq "$(host_service_state systemd demo "$U/demo.service")" "running"
    _s_end
}

#[test]
# A unit not on the user unit path cannot be enabled, and the manager's words
# say so.
it_fails_an_install_of_a_unit_off_the_user_path() {
    _s_setup
    host_service_text systemd demo d 1 1 /bin /bin/sh > "$R/demo.service"
    host_service_install systemd demo "$R/demo.service"; assert_eq "$?" "1"
    assert_contains "$HOST_SERVICE_WHY" "does not exist"
    _s_end
}

#[test]
# A unit whose program cannot be started is a failed install with the
# manager's words, and is left disabled and stopped, rather than enabled or
# retried every RestartSec by Restart=on-failure.
it_disables_a_unit_whose_start_failed() {
    _s_setup
    _s_unit "$R/no/such/program"
    host_service_install systemd demo "$U/demo.service"; assert_eq "$?" "1"
    assert_contains "$HOST_SERVICE_WHY" "control process exited"
    assert_contains "$(_s_calls)" "systemctl --user disable --now demo.service"
    [ -f "$R/st/enabled.demo.service" ]; assert_ne "$?" "0" "the unit is still enabled"
    [ -f "$R/st/retry.demo.service" ]; assert_ne "$?" "0" "a restart is still scheduled"
    _s_end
}

#[test]
# Lingering refused is still an installed service, one that stops at logout,
# and the note says that.
it_says_when_lingering_could_not_be_had() {
    _s_setup
    _s_unit
    _s_rule loginctl 'enable-linger*' 1 "Access denied"
    host_service_install systemd demo "$U/demo.service"; assert_eq "$?" "0" "$HOST_SERVICE_WHY"
    assert_contains "$HOST_SERVICE_NOTE" "Access denied"
    _s_end
}

#[test]
# Removing under systemd disables and stops the unit, takes the file and
# reloads; a manager that refuses the stop leaves the file and says why.
it_removes_under_systemd_and_fails_where_the_manager_refused() {
    _s_setup
    _s_unit
    host_service_install systemd demo "$U/demo.service"
    host_service_remove systemd demo "$U/demo.service"; assert_eq "$?" "0"
    assert_contains "$(_s_calls)" "systemctl --user disable --now demo.service"
    [ -e "$U/demo.service" ]; assert_ne "$?" "0" "the unit file is still there"
    assert_eq "$(host_service_state systemd demo "$U/demo.service")" "not installed"
    _s_unit
    _s_rule systemctl '--user disable*' 1 "Failed to disable unit: Access denied"
    host_service_remove systemd demo "$U/demo.service"; assert_eq "$?" "1"
    assert_contains "$HOST_SERVICE_WHY" "Access denied"
    [ -e "$U/demo.service" ]; assert_eq "$?" "0" "the file went though the unit was not stopped"
    _s_end
}

#[test]
# Removing what is not installed is nothing to do, and succeeds.
it_removes_what_is_not_there_as_a_success() {
    _s_setup
    host_service_remove systemd demo "$U/demo.service"; assert_eq "$?" "0"
    host_service_remove launchd demo "$R/agents/demo.plist"; assert_eq "$?" "0"
    assert_not_contains "$(_s_calls)" "disable"
    assert_not_contains "$(_s_calls)" "bootout"
    _s_end
}

#[test]
# Installing under launchd enables the label, so one disabled earlier can be
# loaded, and loads the agent into the user's own domain, with or without a
# GUI login.
it_installs_under_launchd_into_the_user_domain() {
    _s_setup
    local uid; uid="$(id -u)"
    _s_agent; : > "$R/st/disabled.demo"
    host_service_install launchd demo "$R/agents/demo.plist"; assert_eq "$?" "0" "$HOST_SERVICE_WHY"
    assert_contains "$(_s_calls)" "launchctl enable user/$uid/demo"
    assert_contains "$(_s_calls)" "launchctl bootstrap user/$uid $R/agents/demo.plist"
    assert_eq "$(host_service_state launchd demo "$R/agents/demo.plist")" "running"
    : > "$R/st/gui"
    host_service_install launchd demo "$R/agents/demo.plist"; assert_eq "$?" "0" "$HOST_SERVICE_WHY"
    assert_not_contains "$(_s_calls)" "bootstrap gui/"
    _s_end
}

#[test]
# A copy of the agent loaded into the GUI login, as an earlier install or a
# login may have left, is taken out by an install and by a remove, so one
# copy runs and a removed service runs nowhere.
it_takes_out_a_copy_loaded_in_the_gui_login() {
    _s_setup
    local uid; uid="$(id -u)"
    _s_agent; : > "$R/st/gui"; : > "$R/st/loaded.gui.demo"; : > "$R/st/running.gui.demo"
    host_service_install launchd demo "$R/agents/demo.plist"; assert_eq "$?" "0" "$HOST_SERVICE_WHY"
    assert_contains "$(_s_calls)" "launchctl bootout gui/$uid/demo"
    [ -f "$R/st/loaded.gui.demo" ]; assert_ne "$?" "0" "the GUI copy is still loaded"
    : > "$R/st/loaded.gui.demo"
    host_service_remove launchd demo "$R/agents/demo.plist"; assert_eq "$?" "0" "$HOST_SERVICE_WHY"
    [ -f "$R/st/loaded.gui.demo" ]; assert_ne "$?" "0" "the GUI copy is still loaded after remove"
    [ -f "$R/st/loaded.user.demo" ]; assert_ne "$?" "0" "the user copy is still loaded after remove"
    _s_end
}

#[test]
# A second install takes the loaded agent out and waits until launchd no
# longer has it before loading the new one.
it_reinstalls_under_launchd_once_the_old_agent_is_gone() {
    _s_setup
    _s_agent
    host_service_install launchd demo "$R/agents/demo.plist"; assert_eq "$?" "0" "$HOST_SERVICE_WHY"
    printf '2\n' > "$R/st/lag"
    host_service_install launchd demo "$R/agents/demo.plist"; assert_eq "$?" "0" "$HOST_SERVICE_WHY"
    assert_contains "$(_s_calls)" "launchctl bootout user/$(id -u)/demo"
    assert_ne "$_S_SLEPT" "0" "nothing was waited for"
    assert_eq "$(host_service_state launchd demo "$R/agents/demo.plist")" "running"
    _s_end
}

#[test]
# An old agent that never goes is a failed install, and nothing is loaded over
# it.
it_fails_a_reinstall_whose_old_agent_never_goes() {
    _s_setup
    _s_agent
    host_service_install launchd demo "$R/agents/demo.plist"
    printf '1000\n' > "$R/st/lag"
    host_service_install launchd demo "$R/agents/demo.plist"; assert_eq "$?" "1"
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
    _s_agent
    host_service_install launchd demo "$R/agents/demo.plist"
    _s_rule launchctl 'bootstrap *' 5 "Bootstrap failed: 5: Input/output error"
    host_service_install launchd demo "$R/agents/demo.plist"; assert_eq "$?" "1"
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
    _s_agent
    host_service_install launchd demo "$R/agents/demo.plist"
    host_service_remove launchd demo "$R/agents/demo.plist"; assert_eq "$?" "0"
    assert_contains "$(_s_calls)" "launchctl bootout user/$(id -u)/demo"
    [ -e "$R/agents/demo.plist" ]; assert_ne "$?" "0" "the agent file is still there"
    _s_agent
    host_service_install launchd demo "$R/agents/demo.plist"
    _s_rule launchctl 'bootout *' 1 "Boot-out failed: 1: Operation not permitted"
    host_service_remove launchd demo "$R/agents/demo.plist"; assert_eq "$?" "1"
    assert_contains "$HOST_SERVICE_WHY" "Operation not permitted"
    [ -e "$R/agents/demo.plist" ]; assert_eq "$?" "0" "the file went though the agent was not taken out"
    _s_end
}

#[test]
# One word for the state: not installed with no file, else running or stopped
# by what the manager says, and unknown, status 1, where it cannot be asked or
# its job list does not show the agent loaded in another domain.
it_says_running_stopped_unknown_or_not_installed() {
    _s_setup
    assert_eq "$(host_service_state systemd demo "$U/demo.service")" "not installed"
    _s_unit; _s_agent
    assert_eq "$(host_service_state systemd demo "$U/demo.service")" "stopped"
    : > "$R/st/active.demo.service"
    assert_eq "$(host_service_state systemd demo "$U/demo.service")" "running"
    : > "$R/st/nobus"
    assert_eq "$(host_service_state systemd demo "$U/demo.service")" "unknown"
    host_service_state systemd demo "$U/demo.service" >/dev/null; assert_eq "$?" "1"
    assert_eq "$(host_service_state launchd demo "$R/agents/demo.plist")" "stopped"
    : > "$R/st/loaded.user.demo"
    assert_eq "$(host_service_state launchd demo "$R/agents/demo.plist")" "stopped"
    : > "$R/st/running.user.demo"
    assert_eq "$(host_service_state launchd demo "$R/agents/demo.plist")" "running"
    : > "$R/st/gui"
    assert_eq "$(host_service_state launchd demo "$R/agents/demo.plist")" "unknown"
    rm -f "$R/st/gui"
    _s_rule launchctl 'list*' 1 "Could not connect"
    assert_eq "$(host_service_state launchd demo "$R/agents/demo.plist")" "unknown"
    _s_end
}

#[test]
# The per-user directory each manager reads.
it_names_the_directory_each_manager_reads() {
    assert_eq "$(HOME=/h XDG_CONFIG_HOME="" host_service_dir systemd)" "/h/.config/systemd/user"
    assert_eq "$(HOME=/h XDG_CONFIG_HOME=/c host_service_dir systemd)" "/c/systemd/user"
    assert_eq "$(HOME=/h host_service_dir launchd)" "/h/Library/LaunchAgents"
}
