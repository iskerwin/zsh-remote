#!/bin/zsh
# A local fake ssh plays the device for the real Expect script; no network, no real credentials.
emulate -L zsh
setopt err_return pipe_fail
unsetopt bgnice
local here=${${(%):-%x}:A:h}
source $here/util.zsh
source $here/ui-fallback.zsh
local tmp=$(mktemp -d)
trap 'command rm -rf -- "$tmp"' EXIT
# Load the protocol files in the plugin's order; not agent.zsh (it checks and starts ssh-agent on load); compdef is a no-op
print -r -- "compdef() { :; }
source ${(q)here}/lib.zsh
for f in picker ssh sftp telnet ftp; do source ${(q)here}/\$f.zsh; done" > $tmp/load.zsh
local -i passed=0
assert() {
    [[ $2 == $3 ]] || { print -ru2 -- "$1: expected ${(qqq)2}, got ${(qqq)3}"; exit 1; }
    (( ++passed ))
}
mkdir -p $tmp/bin
cat > $tmp/bin/ssh <<'EOF'
#!/bin/zsh -f
stty -echo
local prompt='sw#' line
[[ $DEVICE_CASE == vrp ]] && prompt='<sw>'
[[ $DEVICE_CASE == enable-eof ]] && prompt='sw>'
print -n -- "$prompt"
while IFS= read -r line; do
    line=${line%$'\r'}
    print -r -- "$line"
    case $line in
        enable) exit 0 ;;
        'show running-config'|'display current-configuration')
            case $DEVICE_CASE in
                denied) print -r -- '% Permission denied' ;;
                eof) exit 0 ;;
                full)
                    # echo 21 + config 3997 + prompt 3 = 4021 characters in one write: the last read takes expect's
                    # buffer just past 4000 (twice the default match_max of 2000), with the prompt right at the end
                    local i block=''
                    for i in {1..99}; do block+="description ${(l:26::0:)i}"$'\n'; done
                    print -rn -- "${block}${(l:30::x:):-}"$'\n'"end"$'\n'"$prompt"
                    continue ;;
                more*)
                    # The pager prompt arrives in two pieces; after one key the device erases it with backspaces, extra keys echo as a line
                    local key cut=5
                    [[ $DEVICE_CASE == more-late ]] && cut=8
                    print -r -- 'hostname sw'
                    print -rn -- "${${:- --More-- }[1,cut]}"
                    sleep 0.2
                    print -rn -- "${${:- --More-- }[cut+1,-1]}"
                    read -k 1 key
                    print -rn -- "${(pl:10::\b:):-}${(l:10:: :):-}${(pl:10::\b:):-}"
                    read -t 0.3 -k 1 key && print -r -- 'extra key'
                    print -r -- 'interface vlan 1'
                    print -r -- end ;;
                large)
                    local i
                    for i in {1..9000}; do print -r -- "description test-interface-$i"; done
                    print -r -- end ;;
                *) print -r -- 'hostname sw'
                   if [[ $DEVICE_CASE == vrp ]]; then print -r -- return; else print -r -- end; fi ;;
            esac
            ;;
        exit|quit) exit 0 ;;
    esac
    print -n -- "$prompt"
done
EOF
chmod +x $tmp/bin/ssh
# Homebrew's and macOS's expect behave differently when the buffer fills, so test both
local out rc scenario expect
local -a expects=( $commands[expect] )
[[ -x /usr/bin/expect && $commands[expect] != /usr/bin/expect ]] && expects+=( /usr/bin/expect )
for expect in $expects; do
    for scenario in ios vrp large full more more-late denied eof enable-eof; do
        rc=0
        out=$(PATH="$tmp/bin:$PATH" DEVICE_CASE=$scenario NETBAK_PASS=test-only \
            _rmt_timeout 15 $expect "$here/net-backup.exp" demo 2>"$tmp/error") || rc=$?
        case $scenario in
            ios) assert "$expect: IOS config" $'hostname sw\nend' "$out" ;;
            vrp) assert "$expect: VRP config" $'hostname sw\nreturn' "$out" ;;
            large)
                assert "$expect: large config first line" 'description test-interface-1' "${${(f)out}[1]}"
                assert "$expect: large config last line" end "${${(f)out}[-1]}"
                assert "$expect: large config no buffer loss" 9001 "${#${(f)out}}" ;;
            full) assert "$expect: prompt arriving as the buffer fills" 101 "${#${(f)out}}" ;;
            more*) assert "$expect: $scenario pages once" $'hostname sw\ninterface vlan 1\nend' "$out" ;;
            *) assert "$expect: $scenario fails" 1 "$rc" ;;
        esac
        if [[ $scenario == (ios|vrp|large|full|more*) ]]; then assert "$expect: $scenario succeeds" 0 "$rc"; fi
    done
done

# Concurrent terminals share one fallback agent; fake ssh-add / ssh-agent, no real processes.
mkdir -p $tmp/agent-bin $tmp/agent-home/.ssh
cat > $tmp/agent-bin/agent-stub <<'EOF'
#!/bin/zsh -f
case ${0:t} in
    launchctl) exit 1 ;;
    ssh-add) [[ -f $SSH_AUTH_SOCK ]] && exit 1; exit 2 ;;
    ssh-agent)
        sleep 0.05
        print -r -- start >> "$AGENT_TEST_LOG"
        : > "$2"
        ;;
esac
EOF
chmod +x $tmp/agent-bin/agent-stub
for scenario in ssh-add ssh-agent launchctl; do ln -s agent-stub $tmp/agent-bin/$scenario; done
cat > $tmp/agent-worker.zsh <<'EOF'
compdef() { :; }
source "$AGENT_TEST_SOURCE/lib.zsh" && source "$AGENT_TEST_SOURCE/agent.zsh" || exit 1
[[ $SSH_AUTH_SOCK == "$HOME/.ssh/agent.sock" ]]
EOF
local -a workers
local worker
for worker in {1..12}; do
    env HOME="$tmp/agent-home" SSH_AUTH_SOCK="$tmp/no-agent" \
        PATH="$tmp/agent-bin:$PATH" AGENT_TEST_SOURCE="$here" AGENT_TEST_LOG="$tmp/agent-log" \
        zsh -f "$tmp/agent-worker.zsh" &
    workers+=( $! )
done
for worker in $workers; do wait $worker; done
assert 'concurrent agent starts once' 1 "$(wc -l < "$tmp/agent-log" | tr -d ' ')"
assert 'agent lock is private' 600 "$(zmodload -F zsh/stat b:zstat; m=$(zstat -o +mode -- "$tmp/agent-home/.ssh/agent.sock.lock"); print -r -- ${m[-3,-1]})"
# File transfer (sftp-open in sftp.zsh, ftp-open in ftp.zsh):
# - sftp-open: hosts with key login pass only the alias to lftp; password-only hosts add -u <user> so lftp prompts; sftp without lftp
# - ftp-open: address, port and user from ftp_config; the password comes from the keychain via LFTP_PASSWORD, never in arguments; no User means anonymous
# Fake ssh: -F (telnet / ftp files) goes to the real ssh for parsing, other -G returns a fixed user and refuses keys for pw; no network.
# Fake keychain (security / secret-tool) stores passwords as $KC_DIR/<service>.<account>, never the real keychain.
mkdir -p $tmp/sftp-bin $tmp/sftp-nolftp $tmp/kc
print -r -- $'Host web pw\n    HostName 192.0.2.10' > $tmp/sftp-config
print -r -- $'Host sw\n    HostName 192.0.2.20' > $tmp/sftp-telnet
print -r -- $'Host nas\n    HostName 192.0.2.30\n    User admin\n    #_Proto ftps\nHost pub\n    HostName 192.0.2.31\n    Port 2121\nHost plain\n    HostName 192.0.2.32\n    User bob' > $tmp/sftp-ftp
for worker in lftp sftp mc; do
    print -r -- $'#!/bin/sh\necho "${0##*/} $* | pw=$LFTP_PASSWORD" > "$SFTP_TEST_LOG"' > $tmp/sftp-bin/$worker
    chmod +x $tmp/sftp-bin/$worker
done
print -r -- '#!/bin/sh
case " $* " in
    *" -F "*) exec "$REAL_SSH" "$@" ;;
    *" -G "*) printf "user root\nhostname 192.0.2.10\nport 22\n" ;;
    *" pw true ") echo "root@192.0.2.10: Permission denied (publickey,password)." >&2; exit 255 ;;
esac' > $tmp/sftp-bin/ssh
print -r -- '#!/bin/sh
# security {find,add,delete}-generic-password -s <service> -a <account> [-w]
cmd=$1; shift; s=; a=; w=
while [ $# -gt 0 ]; do
    case $1 in -s) s=$2; shift ;; -a) a=$2; shift ;; -l) shift ;; -w) w=1 ;; esac
    shift
done
f="$KC_DIR/$s.$a"
case $cmd in
    find-generic-password) [ -f "$f" ] || exit 44; [ -n "$w" ] && cat "$f"; exit 0 ;;
    add-generic-password) IFS= read -r pw && printf %s "$pw" > "$f" ;;
    delete-generic-password) [ -f "$f" ] && rm -f "$f" ;;
esac' > $tmp/sftp-bin/security
print -r -- '#!/bin/sh
# secret-tool {lookup,store [--label=…],clear} service <service> account <account>
cmd=$1; shift; [ "${1#--label}" != "$1" ] && shift
f="$KC_DIR/$2.$4"
case $cmd in
    lookup) [ -f "$f" ] && cat "$f" ;;
    store) IFS= read -r pw && printf %s "$pw" > "$f" ;;
    clear) rm -f "$f" ;;
esac' > $tmp/sftp-bin/secret-tool
chmod +x $tmp/sftp-bin/ssh $tmp/sftp-bin/security $tmp/sftp-bin/secret-tool
ln -s $tmp/sftp-bin/sftp $tmp/sftp-nolftp/sftp
for worker in zsh ssh; do ln -s $commands[$worker] $tmp/sftp-nolftp/$worker; done
export REAL_SSH=$commands[ssh] KC_DIR=$tmp/kc SFTP_TEST_LOG=$tmp/sftp-log \
    REMOTE_SSH_CONFIG=$tmp/sftp-config REMOTE_TELNET_CONFIG=$tmp/sftp-telnet REMOTE_FTP_CONFIG=$tmp/sftp-ftp
# open_run <PATH> <command> <args…>: run under zsh -f with the files loaded, print what fake lftp / sftp recorded; stdin from the caller
open_run() {
    local path_=$1; shift
    command rm -f -- "$tmp/sftp-log"
    PATH=$path_ zsh -f -c 'source "$1"; shift; "$@"' _ "$tmp/load.zsh" "$@" &>/dev/null || return
    [[ ! -e $tmp/sftp-log ]] || command cat -- "$tmp/sftp-log"
}
local bin="$tmp/sftp-bin:$PATH"
assert 'sftp-open: key host gets the bare alias' 'lftp sftp://web | pw=' "$(open_run $bin sftp-open web </dev/null)"
assert 'sftp-open: password host makes lftp prompt' 'lftp -u root sftp://pw | pw=' "$(open_run $bin sftp-open pw </dev/null)"
assert 'sftp-open: falls back to sftp without lftp' 'sftp web | pw=' "$(open_run $tmp/sftp-nolftp sftp-open web </dev/null)"
rc=0; open_run $tmp/sftp-nolftp ssh-pick </dev/null >/dev/null || rc=$?
assert 'pick: without fzf the picker fails, the open commands still load' 1 "$rc"
assert 'ftp-open: anonymous, non-default port in the URL' 'lftp ftp://192.0.2.31:2121 | pw=' "$(open_run $bin ftp-open pub </dev/null)"
rc=0; open_run $bin ftp-open web </dev/null >/dev/null || rc=$?
assert 'ftp-open: an SSH host is not an FTP host' 1 "$rc"
assert 'ftp-open: first login stores the password, lftp gets it via env' \
    'lftp --env-password -u admin ftps://192.0.2.30 | pw=first pw' "$(print -r -- 'first pw' | open_run $bin ftp-open nas)"
assert 'ftp-open: password stored under service ftp-open' 'first pw' "$(<$tmp/kc/ftp-open.nas)"
print -rn -- s3cret > $tmp/kc/ftp-open.nas
assert 'ftp-open: stored password reused, never in argv' \
    'lftp --env-password -u admin ftps://192.0.2.30 | pw=s3cret' "$(open_run $bin ftp-open nas </dev/null)"
open_run $bin ftp-open --forget nas </dev/null >/dev/null
assert 'ftp-open --forget removes the stored password' no "$([[ -e $tmp/kc/ftp-open.nas ]] && print yes || print no)"
# --tui: mc with the current directory left and the host right; SFTP via sh:// (system ssh), FTP via ftp:// (mc asks for the password, the keychain one never goes into arguments), no FTPS
assert 'sftp-open --tui: mc, local cwd left, host right' "mc -u $PWD sh://web | pw=" "$(open_run $bin sftp-open --tui web </dev/null)"
rc=0; open_run $tmp/sftp-nolftp sftp-open --tui web </dev/null >/dev/null || rc=$?
assert 'sftp-open --tui: fails without mc' 1 "$rc"
print -rn -- s3cret > $tmp/kc/ftp-open.plain
assert 'ftp-open --tui: mc gets user and host, no password' "mc -u $PWD ftp://bob@192.0.2.32/ | pw=" "$(open_run $bin ftp-open --tui plain </dev/null)"
command rm -f -- $tmp/kc/ftp-open.plain
assert 'ftp-open --tui: anonymous, non-default port' "mc -u $PWD ftp://192.0.2.31:2121/ | pw=" "$(open_run $bin ftp-open --tui pub </dev/null)"
rc=0; open_run $bin ftp-open --tui nas </dev/null >/dev/null || rc=$?
assert 'ftp-open --tui: FTPS refused (mc has no TLS)' 1 "$rc"

# Pickers: a fake fzf records its arguments and input and selects $PICK; the four open commands are replaced by recorders
print -r -- '#!/bin/sh
[ "$1" = --version ] && { echo "0.70.0 (fake)"; exit 0; }
printf "%s\n" "$@" > "$PICK_ARGS"
# $PICK_TUI simulates ^O: the print(tui) action outputs a tui line first
[ -n "$PICK_TUI" ] && echo tui
tee "$PICK_LIST" | awk -F "\t" -v p="$PICK" "\$1 == p && !done { print; done = 1 }"' > $tmp/sftp-bin/fzf
print -r -- "#!/bin/sh
exec zsh -f ${(q)here}/helper \"\$@\"" > $tmp/pick-helper
chmod +x $tmp/sftp-bin/fzf $tmp/pick-helper
# pick_run <picked alias> <picker> [args…] → the open command called and its arguments
pick_run() {
    command rm -f -- "$tmp/sftp-log"
    (
        export PATH="$tmp/sftp-bin:$PATH" PICK_ARGS=$tmp/pick-args PICK_LIST=$tmp/pick-list PICK=$1
        shift
        source $tmp/load.zsh
        _RMT_HELPER=$tmp/pick-helper
        for f in ssh-to sftp-open telnet-to ftp-open; do
            functions[$f]="print -r -- \"$f \$*\" > \"\$SFTP_TEST_LOG\""
        done
        "$@" </dev/null
    ) &>$tmp/pick-out
    local rc=$?
    [[ -e $tmp/sftp-log ]] && command cat -- "$tmp/sftp-log"
    return rc
}
listed() { print -r -- ${(j: :)${(f)"$(cut -f1 $tmp/pick-list | command grep .)"}}; }
has_arg() { command grep -qx -e "$1" $tmp/pick-args && print yes; }
assert 'ssh-pick: Enter runs ssh-to' 'ssh-to web' "$(pick_run web ssh-pick we)"
assert 'ssh-pick: lists ssh config hosts only' 'web pw' "$(listed)"
assert 'ssh-pick: query reaches fzf' yes "$(has_arg --query=we)"
assert 'ssh-pick: has ^A' yes "$(command grep -q '^--bind=ctrl-a:' $tmp/pick-args && print yes)"
assert 'sftp-pick: Enter runs sftp-open' 'sftp-open pw' "$(pick_run pw sftp-pick)"
assert 'sftp-pick: lists ssh config hosts' 'web pw' "$(listed)"
assert 'telnet-pick: Enter runs telnet-to' 'telnet-to sw' "$(pick_run sw telnet-pick)"
assert 'telnet-pick: lists telnet_config only' sw "$(listed)"
assert 'telnet-pick: no ^A' no "$(command grep -q '^--bind=ctrl-a:' $tmp/pick-args && print yes || print no)"
assert 'ftp-pick: Enter runs ftp-open' 'ftp-open nas' "$(pick_run nas ftp-pick)"
assert 'ftp-pick: lists ftp_config only' 'nas pub plain' "$(listed)"
assert 'ftp-pick: FTP rows show the icon, not the port' no "$(cut -f4 $tmp/pick-list | command grep -qE '(^|─ )(990|21) ' && print yes || print no)"
assert 'ftp-pick: ^E edits the ftp file' yes "$(has_arg "--bind=ctrl-e:execute($tmp/pick-helper edit-config ftp)+reload($tmp/pick-helper hosts ftp)")"
assert 'pick: -- keeps a dash query' 'ssh-to web' "$(pick_run web ssh-pick -- -x)"
assert 'pick: dash query reaches fzf' yes "$(has_arg --query=-x)"
rc=0; pick_run '' ssh-pick -x >/dev/null || rc=$?
assert 'pick: unknown option fails' 2 "$rc"
assert 'sftp-pick: ^O opens with sftp-open --tui' 'sftp-open --tui pw' "$(PICK_TUI=1 pick_run pw sftp-pick)"
assert 'sftp-pick: ^O is bound' yes "$(command grep -q '^--bind=ctrl-o:transform:' $tmp/pick-args && print yes)"
assert 'ftp-pick: ^O opens with ftp-open --tui' 'ftp-open --tui nas' "$(PICK_TUI=1 pick_run nas ftp-pick)"
pick_run web ssh-pick >/dev/null
assert 'ssh-pick: no ^O' no "$(command grep -q '^--bind=ctrl-o:transform:' $tmp/pick-args && print yes || print no)"
assert '\\<Tab> completion: no ^O' no "$(source $tmp/load.zsh; local -a reply; _rmt_pick_fzf_args sftp; [[ ${(M)reply:#--bind=ctrl-o:transform:*} != '' ]] && print yes || print no)"
local help
help=$(pick_run '' ftp-pick -h; command cat -- $tmp/pick-out)
assert 'ftp-pick -h: keys, ftp config and lftp commands' yes "${${(M)help:#*ftp-open*'^T'*'#_Proto ftps'*'mirror -R'*}:+yes}"
assert 'ftp-pick -h: no ^A' no "$([[ $help == *'^A'* ]] && print yes || print no)"
assert 'ftp-pick -h: ^O and mc keys' yes "${${(M)help:#*'^O'*mc*F5*}:+yes}"
help=$(pick_run '' ssh-pick -h; command cat -- $tmp/pick-out)
assert 'ssh-pick -h: ssh session commands' yes "$([[ $help == *'~.'* ]] && print yes)"
assert 'ssh-pick -h: no lftp or telnet commands' no "$([[ $help == *(mirror|'Ctrl-] quit')* ]] && print yes || print no)"
assert 'ssh-pick -h: no ^O' no "$([[ $help == *'^O'* ]] && print yes || print no)"
help=$(pick_run '' telnet-pick -h; command cat -- $tmp/pick-out)
assert 'telnet-pick -h: telnet session commands' yes "${${(M)help:#*'Ctrl-] quit'*}:+yes}"
# \<Tab> completion: _fzf_complete appends $PICK to the line (no fzf needed); check the rewritten line
# tab_run <picked alias> <completion function> <text before the cursor> → the rewritten LBUFFER
tab_run() {
    ( source $tmp/load.zsh
      _RMT_HELPER=$tmp/pick-helper
      _fzf_complete() { command cat >/dev/null; LBUFFER+=$PICK; }
      PICK=$1 LBUFFER=$3 RBUFFER=' | tee log' prefix=
      $2 >/dev/null 2>&1 || :   # returns 1 when nothing is picked
      [[ $RBUFFER == ' | tee log' ]] || print -r -- "right side changed: $RBUFFER"
      print -r -- "$LBUFFER" )
}
export PATH="$tmp/sftp-bin:$PATH"
assert 'ftp \<Tab>: ftp is kept' 'ftp nas' "$(tab_run nas _fzf_complete_ftp 'ftp ')"
assert 'sftp-open \<Tab>: line kept' 'sftp-open web' "$(tab_run web _fzf_complete_sftp-open 'sftp-open ')"
assert 'sftp \<Tab>: options are kept' 'sftp -P 2222 web' "$(tab_run web _fzf_complete_sftp 'sftp -P 2222 ')"
assert 'ftp-open \<Tab>: --tui is kept' 'ftp-open --tui nas' "$(tab_run nas _fzf_complete_ftp-open 'ftp-open --tui ')"
assert 'telnet \<Tab>: telnet is kept' 'telnet sw' "$(tab_run sw _fzf_complete_telnet 'telnet ')"
assert 'ssh \<Tab>: ssh and typed arguments are kept' 'ssh -p 2222 web' "$(tab_run web _fzf_complete_ssh 'ssh -p 2222 ')"
assert 'ssh-to \<Tab>: line kept' 'ssh-to web' "$(tab_run web _fzf_complete_ssh-to 'ssh-to ')"
assert 'ssh \<Tab>: an assignment before ssh is kept' 'FOO=1 ssh web' "$(tab_run web _fzf_complete_ssh 'FOO=1 ssh ')"
# fzf --zsh loaded after the plugin redefines _fzf_complete_ssh / _telnet; the first prompt takes them back
claimed=$(source $tmp/load.zsh
    _fzf_complete_ssh() { print stub; }; _fzf_complete_telnet() { print stub; }
    for f in $precmd_functions; do $f; done
    print -r -- ${functions[_fzf_complete_ssh]:#*stub*}:${functions[_fzf_complete_telnet]:#*stub*}:${precmd_functions[(r)_rmt_fzf_reclaim]-})
assert 'fzf loaded later: the first prompt installs the pickers and drops the hook' yes \
    "$([[ $claimed == *'_rmt_fzf_complete ssh'*:*'_rmt_fzf_complete telnet'*: ]] && print yes)"
# What fzf returns is a row (post runs with ksh_arrays, as fzf calls it); telnet and ftp get an address they can use, the others the alias
post_run() { ( source $tmp/load.zsh; REMOTE_TELNET_CONFIG=$tmp/post.telnet REMOTE_FTP_CONFIG=$tmp/post.ftp
    local kind=$2 _rmt_address=$3; setopt ksh_arrays; print -r -- $1$'\tx\ty' | _rmt_fzf_complete_post 2>$tmp/post.err ) }
print -r -- $'Host sw1\n    HostName 192.0.2.1\nHost sw2\n    HostName 192.0.2.2\n    Port 2323' > $tmp/post.telnet
print -r -- $'Host nas1\n    HostName nas.example.com\nHost sec1\n    HostName fixture.invalid\n    #_Proto ftps\nHost sec2\n    HostName fixture.invalid\n    #_Proto ftps\n    Port 2121' > $tmp/post.ftp
assert 'telnet \<Tab>: the address of the alias' 192.0.2.1 "$(post_run sw1 telnet 1)"
assert 'telnet \<Tab>: the port when it is not 23' '192.0.2.2 2323' "$(post_run sw2 telnet 1)"
assert 'ftp \<Tab>: the address of the alias' nas.example.com "$(post_run nas1 ftp 1)"
for name in sec1 sec2; do
    assert "ftp \\<Tab>: FTPS is not filled in ($name)" '' "$(post_run $name ftp 1)"
    assert "ftp \\<Tab>: FTPS points to ftp-open ($name)" yes "$(command grep -q "ftp-open $name" $tmp/post.err && print yes)"
done
assert 'ftp-open \<Tab>: an FTPS alias is fine' sec1 "$(post_run sec1 ftp '')"
assert 'ftp \<Tab>: an unknown alias is not filled in' '' "$(post_run gone ftp 1)"
assert 'telnet \<Tab>: an unknown alias is not filled in' '' "$(post_run gone telnet 1)"
assert 'telnet \<Tab>: an address that cannot be read is not filled in' '' \
    "$( _rmt_resolve() { return 1; }; functions[keep]=$functions[_rmt_resolve]; source $tmp/load.zsh; functions[_rmt_resolve]=$functions[keep]
        REMOTE_TELNET_CONFIG=$tmp/post.telnet; kind=telnet _rmt_address=1; print sw1 | _rmt_fzf_complete_post 2>/dev/null )"
assert '\<Tab>: cancelled, nothing comes back' '' "$(post_run '' ftp 1)"
assert 'telnet-to \<Tab>: the alias' sw2 "$(post_run sw2 telnet '')"
assert '\<Tab>: nothing picked leaves the line' 'ftp ' "$(tab_run '' _fzf_complete_ftp 'ftp ')"
# ssh-ag clear with a fake ssh-add: asks in a terminal, and only removes the keys it listed
# clear_run <answer> [keys, empty for none] [1: the list changes, fail: the second listing prints the same and fails] [arguments] → what the fake agent was told, and the status
print -r -- 'compdef() { :; }
ssh-add() {
    case $1 in
        -l) [[ -s $K/keys ]] || return 1
            command cat $K/keys; [[ $CHANGE != fail || ! -e $K/asked ]] || return 2 ;;
        -D) print removed >> $K/log ;;
    esac
}
source $1/zsh-remote.plugin.zsh
_ui_confirm() { print -r -- "$1" > $K/asked; [[ $CHANGE == 1 ]] && print other > $K/keys; [[ $ANSWER == y ]]; }
ssh-ag clear $=ARGS; print rc=$? >> $K/log' > $tmp/clear.zsh
zmodload zsh/zpty
clear_run() {
    local K=$(mktemp -d $tmp/clear.XXXXXX) out
    [[ -n ${2-k} ]] && print -rl -- ${=2-k1 k2} > $K/keys
    zpty clr "env HOME=$tmp K=$K ANSWER=$1 CHANGE=${3-} ARGS=${4-} zsh -f $tmp/clear.zsh ${(q)here}"
    while zpty -r clr out; do :; done
    zpty -d clr 2>/dev/null
    print -r -- ${(j: :)${(f)"$(<$K/log)"}}
    asked=$K/asked
}
assert 'ssh-ag clear: yes removes the keys' 'removed rc=0' "$(clear_run y)"
assert 'ssh-ag clear: no keeps them' 'rc=1' "$(clear_run n)"
clear_run n 'only-key' >/dev/null
assert 'ssh-ag clear: counts one key as one' 'Remove all keys from the agent (1)?' "$(<$asked)"
assert 'ssh-ag clear: an empty agent' 'rc=1' "$(clear_run y '')"
assert 'ssh-ag clear: the list changed while asking' 'rc=1' "$(clear_run y keys 1)"
assert 'ssh-ag clear: the second listing fails with the same output' 'rc=1' "$(clear_run y keys fail)"
assert 'ssh-ag clear: no extra arguments' 'rc=2' "$(clear_run y keys '' all)"
assert 'ssh-ag clear: no terminal, no removal' 'rc=2' \
    "$(K=$tmp/noterm; mkdir -p $K; print k1 > $K/keys; HOME=$tmp K=$K ANSWER=y CHANGE= ARGS= zsh -f $tmp/clear.zsh $here </dev/null >/dev/null 2>&1; print -r -- ${(f)"$(<$K/log)"})"
assert 'ssh-ag: no key in the picker removes everything' no "$(command grep -q 'ctrl-x' $here/agent.zsh && print yes || print no)"
help=$(source $tmp/load.zsh; ssh-to -h; telnet-to --help; sftp-open -h; ftp-open -h)
assert 'open commands -h list their session commands' yes \
    "${${(M)help:#*ssh-to*'~.'*telnet-to*'Ctrl-] quit'*sftp-open*mirror*ftp-open*'#_Proto ftps'*}:+yes}"

# zsh-ui: the plugin works without it (ui-fallback.zsh) and zsh-ui wins in either load order;
# helper processes load zsh-ui from ZSH_UI_DIR when it is set.
# ssh-add reports a working agent and HOME is temporary, so loading agent.zsh never starts a real ssh-agent
# ssh-cfg / telnet-cfg / ftp-cfg open the protocol's file; not managed by chezmoi, so $VISUAL is used
for k f in ssh $tmp/cfg/ssh telnet $tmp/cfg/telnet ftp $tmp/cfg/ftp; do
    assert "$k-cfg: edits its file" $f "$(env -u ZSH_UI_DIR HOME=$tmp REMOTE_SSH_CONFIG=$tmp/cfg/ssh REMOTE_TELNET_CONFIG=$tmp/cfg/telnet REMOTE_FTP_CONFIG=$tmp/cfg/ftp VISUAL='print -r --' \
        zsh -f -c 'compdef() { :; }; ssh-add() { return 1; }; source $1/zsh-remote.plugin.zsh; $2-cfg' _ $here $k 2>/dev/null)"
done

print -r -- "compdef() { :; }; ssh-add() { return 1; }; HOME=${(q)tmp}" > $tmp/stub.zsh
assert 'fallback without zsh-ui' ui-fallback.zsh \
    "$(env -u ZSH_UI_DIR zsh -f -c 'source $1; source $2/zsh-remote.plugin.zsh 2>/dev/null; print -r -- ${functions_source[_ui_err]:t}' _ $tmp/stub.zsh $here)"
assert 'zsh-ui loaded first wins' zsh-ui \
    "$(env -u ZSH_UI_DIR zsh -f -c 'source $1; _ui_err() { print zsh-ui; }; source $2/zsh-remote.plugin.zsh 2>/dev/null; _ui_err' _ $tmp/stub.zsh $here)"
assert 'zsh-ui loaded later wins' zsh-ui \
    "$(env -u ZSH_UI_DIR zsh -f -c 'source $1; source $2/zsh-remote.plugin.zsh 2>/dev/null; _ui_err() { print zsh-ui; }; _ui_err' _ $tmp/stub.zsh $here)"
mkdir -p $tmp/fake-ui
print -r -- '_ui_err() { print fake-zsh-ui; }' > $tmp/fake-ui/ui.zsh
assert 'helper uses ZSH_UI_DIR' fake-zsh-ui "$(ZSH_UI_DIR=$tmp/fake-ui zsh -f -c 'source $1/lib.zsh; _ui_err' _ $here)"
assert 'helper falls back without ZSH_UI_DIR' ui-fallback.zsh "$(env -u ZSH_UI_DIR zsh -f -c 'source $1/lib.zsh; print -r -- ${functions_source[_ui_err]:t}' _ $here)"

# Helper tools: install commands per platform, required -> error, optional -> one tip per shell
mkdir -p $tmp/pm/brew $tmp/pm/apt $tmp/pm/none
for d in brew apt; do print '#!/bin/sh' > $tmp/pm/$d/${d/apt/apt-get}; chmod +x $tmp/pm/$d/${d/apt/apt-get}; done
inst() { PATH=$tmp/pm/$1 $commands[zsh] -f -c 'source $1/lib.zsh; _rmt_install_cmd $2; print -r -- $REPLY' _ $here $2; }
assert 'install: brew formula' 'brew install midnight-commander' "$(inst brew mc)"
assert 'install: apt package' 'sudo apt install netcat-openbsd' "$(inst apt nc)"
# tinge gets the alias's #_Tags and chooses its rules itself
mkdir -p $tmp/tinge-bin
print -r -- '#!/bin/sh
[ "$1" = --version ] && { echo "tinge 0.3.0"; exit 0; }
echo "$*"' > $tmp/tinge-bin/tinge; chmod +x $tmp/tinge-bin/tinge
# telnet-to checks telnet exists before handing it to tinge; CI runners have none
print -r -- '#!/bin/sh' > $tmp/tinge-bin/telnet; chmod +x $tmp/tinge-bin/telnet
print -r -- 'Host core-sw
    #_Tags switch, ruijie
Host web01' > $tmp/tinge-ssh
tinge_run() { env -u ZSH_UI_DIR PATH=$tmp/tinge-bin:$PATH REMOTE_SSH_CONFIG=$tmp/tinge-ssh REMOTE_TELNET_CONFIG=/dev/null $commands[zsh] -f -c 'compdef() { :; }; source $1/lib.zsh; for f in picker ssh telnet; do source $1/$f.zsh; done; shift; "$@"' _ $here "$@" 2>&1; }
assert 'ssh-to: passes the alias tags to tinge' '--tags switch, ruijie ssh -p 2222 core-sw' "$(tinge_run ssh-to -p 2222 core-sw)"
assert 'ssh-to: no tags for an untagged alias or an address' '--tags  ssh root@10.0.0.1' "$(tinge_run ssh-to root@10.0.0.1)"
assert 'telnet-to: tinge chooses by the command' 'telnet 10.0.0.2 23' "$(tinge_run telnet-to 10.0.0.2 23)"
# A tinge without --tags (before 0.3.0): warn once and connect without it
mkdir -p $tmp/tinge-old; print -r -- '#!/bin/sh
[ "$1" = --version ] && { echo "tinge 0.2.0"; exit 0; }
echo "TINGE $*"' > $tmp/tinge-old/tinge; chmod +x $tmp/tinge-old/tinge
print -r -- '#!/bin/sh
echo "SSH $*"' > $tmp/tinge-old/ssh; chmod +x $tmp/tinge-old/ssh
old=$(env -u ZSH_UI_DIR PATH=$tmp/tinge-old:$PATH REMOTE_SSH_CONFIG=$tmp/tinge-ssh $commands[zsh] -f -c 'compdef() { :; }; source $1/lib.zsh; for f in picker ssh; do source $1/$f.zsh; done; ssh-to web01; ssh-to web01' _ $here 2>&1)
assert 'ssh-to: tinge before 0.3.0 falls back to ssh, warning once' '1 2 0' \
    "$(print -r -- $old | command grep -c 'older than 0.3.0') $(print -r -- $old | command grep -c '^SSH web01') $(print -r -- $old | command grep -c TINGE)"
assert 'install: full command anywhere' 'brew install iskerwin/tap/tinge' "$(inst apt tinge)"
assert 'install: Linux-only tool without apt' 'install secret-tool with your package manager' "$(inst brew secret-tool)"
assert '_rmt_need: error names the caller and the command' '✗ telnet-to needs telnet — sudo apt install telnet' \
    "$(env -u ZSH_UI_DIR PATH=$tmp/pm/apt $commands[zsh] -f -c 'source $1/lib.zsh; _rmt_need telnet telnet-to' _ $here 2>&1)"
assert '_rmt_tip: once per shell' 1 \
    "$(env -u ZSH_UI_DIR PATH=$tmp/pm/brew $commands[zsh] -f -c 'source $1/lib.zsh; _rmt_tip tinge x; _rmt_tip tinge x' _ $here 2>&1 | command grep -c Tip)"
assert '_rmt_tip: REMOTE_TIPS=0 is silent' '' \
    "$(env -u ZSH_UI_DIR REMOTE_TIPS=0 zsh -f -c 'source $1/lib.zsh; _rmt_tip tinge x' _ $here 2>&1)"
rc=0; env -u ZSH_UI_DIR PATH=$tmp/pm/none HOME=$tmp $commands[zsh] -f -c 'compdef() { :; }; ssh-add() { return 1; }; source $1/zsh-remote.plugin.zsh; remote-doctor' _ $here >/dev/null 2>&1 || rc=$?
assert 'remote-doctor: fails when a required tool is missing' 1 $rc
# ^T for Telnet / FTP without nc: zsh's ztcp
mkdir -p $tmp/nonc; for c in zsh perl ssh cat awk grep sed tr cut sort head tail mktemp rm; do ln -s ${commands[$c]} $tmp/nonc/$c; done
print -rl -- 'Host shut' '  HostName 127.0.0.1' '  Port 9' > $tmp/probe_cfg
assert 'probe without nc: closed port' 1 "$(env -u ZSH_UI_DIR PATH=$tmp/nonc REMOTE_TELNET_CONFIG=$tmp/probe_cfg $commands[zsh] -f $here/helper probe telnet shut 2>&1 | command grep -c 'Port 9 closed')"

# fzf versions: older than 0.58 is refused with the upgrade hint; newer options only when fzf has them
mkdir -p $tmp/fzfver
fzfver() {  # fzfver <version> → ssh-pick's error, or which of --ghost / --preview-wrap-sign it passed
    print -r -- "#!/bin/sh
[ \"\$1\" = --version ] && { echo '$1 (fake)'; exit 0; }
printf '%s\n' \"\$@\" > $tmp/fzfver/args; cat >/dev/null; exit 1" > $tmp/fzfver/fzf
    chmod +x $tmp/fzfver/fzf; command rm -f $tmp/fzfver/args
    env -u ZSH_UI_DIR -u FZF_DEFAULT_OPTS PATH=$tmp/fzfver:${PATH#$tmp/sftp-bin:} HOME=$tmp REMOTE_SSH_CONFIG=/dev/null \
        zsh -f -c 'compdef() { :; }; ssh-add() { return 1; }; source $1/zsh-remote.plugin.zsh; ssh-pick' _ $here > $tmp/fzfver/out 2>&1 || true   # ssh-pick fails here on purpose
    command grep -o 'needs fzf 0.58 or newer, found [0-9.]*' $tmp/fzfver/out || true
    [[ -e $tmp/fzfver/args ]] && print -r -- "ghost=$(command grep -c '^--ghost=' $tmp/fzfver/args) wrap=$(command grep -c '^--preview-wrap-sign=' $tmp/fzfver/args)"
}
assert 'fzf 0.44: refused' 'needs fzf 0.58 or newer, found 0.44.1' "$(fzfver 0.44.1)"
assert 'fzf 0.60: no --ghost, no --preview-wrap-sign' 'ghost=0 wrap=0' "$(fzfver 0.60.3)"
assert 'fzf 0.61: --ghost' 'ghost=1 wrap=0' "$(fzfver 0.61.0)"
assert 'fzf 0.68: both' 'ghost=1 wrap=1' "$(fzfver 0.68.0)"
print -r -- "$passed passed"
