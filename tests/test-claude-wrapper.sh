#!/usr/bin/env bash
# Tests for the claude() and claude-personal() wrappers in zsh/.zshrc.tmpl. Each case extracts the functions, runs a
# wrapper under `zsh -f` with a stub claude on PATH and a scratch HOME, and checks which config directory and
# arguments claude received, and that the account check refuses a sign-in from the wrong organisation.
# Run: bash tests/test-claude-wrapper.sh
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
passes=0
failures=0

# check <description> <expected> <actual>: record PASS when <actual> equals <expected>.
check() {
    if [[ "$3" == "$2" ]]; then
        passes=$((passes + 1))
        echo "PASS $1"
    else
        failures=$((failures + 1))
        printf 'FAIL %s\n  expected: %q\n  actual:   %q\n' "$1" "$2" "$3"
    fi
}

if ! command -v zsh >/dev/null 2>&1; then
    echo "SKIP all (zsh not installed)"
    exit 0
fi

# A HOME holding a space proves the wrappers quote every path they pass on.
home="$tmp/home dir"
work_dir="$home/.claude"
personal_dir="$home/.claude-personal"
stale_dir="$tmp/stale dir"
mkdir -p "$tmp/bin" "$work_dir" "$personal_dir" "$stale_dir" "$tmp/out"

# The claude stub logs every call, and records the argv, directory and inspected variables of the latest one. It
# stands in for the sign-in store: a config directory is signed in to the organisation named in its `org` file.
# `auth status` prints that organisation as the real command does, or fails with no file; `auth login` signs in to
# WRAPPER_TEST_LOGIN_ORG, or fails when it is unset. WRAPPER_TEST_STATUS_RAW replaces the status output.
cat > "$tmp/bin/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$WRAPPER_TEST_OUT/claude-calls"
printf '%s\n' "$@" > "$WRAPPER_TEST_OUT/claude-argv"
pwd -P > "$WRAPPER_TEST_OUT/claude-cwd"
for name in CLAUDE_CONFIG_DIR TEST_NUGET_PAT CLAUDE_CODE_NO_FLICKER SSH_AUTH_SOCK; do
    printf '%s=%s\n' "$name" "${!name-<unset>}"
done > "$WRAPPER_TEST_OUT/claude-env"
dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
if [[ "${1-} ${2-}" == "auth status" ]]; then
    if [[ -n "${WRAPPER_TEST_STATUS_RAW-}" ]]; then
        printf '%s\n' "$WRAPPER_TEST_STATUS_RAW"
        exit 0
    fi
    if [[ ! -f "$dir/org" ]]; then
        printf '%s\n' '{' '  "loggedIn": false' '}'
        exit 1
    fi
    printf '%s\n' '{' '  "loggedIn": true,' "  \"orgId\": \"$(cat "$dir/org")\"," '  "orgName": "Fixture"' '}'
elif [[ "${1-} ${2-}" == "auth login" ]]; then
    if [[ -z "${WRAPPER_TEST_LOGIN_ORG-}" ]]; then
        exit 1
    fi
    printf '%s\n' "$WRAPPER_TEST_LOGIN_ORG" > "$dir/org"
fi
EOF

# The wrappers must never call envchain; the stub only logs a call so a case can prove there was none.
cat > "$tmp/bin/envchain" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$WRAPPER_TEST_OUT/envchain-calls"
EOF

chmod +x "$tmp/bin/"*

# Every wrapper runs from a caller directory holding a space; claude must start there.
caller="$tmp/work dir"
mkdir -p "$caller"
cd "$caller"
caller_physical=$(pwd -P)

# Extract the wrappers, once with both organisation IDs hydrated and once with neither (the public seeds' state), and
# the NuGet PAT export block once with a configured namespace and once with none.
functions=$(awk '/^claude-arg-mode\(\) \{$/,/^}$/; /^claude-account-check\(\) \{$/,/^}$/;
    /^claude-launch-env\(\) \{$/,/^}$/;
    /^claude\(\) \{$/,/^}$/; /^claude-personal\(\) \{$/,/^}$/' "$repo_root/zsh/.zshrc.tmpl")
with_ids=${functions//__CLAUDE_WORK_ORG_ID__/org-work}
printf '%s\n' "${with_ids//__CLAUDE_PERSONAL_ORG_ID__/org-personal}" > "$tmp/wrappers.zsh"
no_ids=${functions//__CLAUDE_WORK_ORG_ID__/}
printf '%s\n' "${no_ids//__CLAUDE_PERSONAL_ORG_ID__/}" > "$tmp/wrappers-noid.zsh"
pat_block=$(awk '/^if \[\[ -n "__NUGET_NAMESPACE__" \]\]; then$/,/^fi$/' "$repo_root/zsh/.zshrc.tmpl")
printf '%s\n' "${pat_block//__NUGET_NAMESPACE__/testns}" > "$tmp/pat.zsh"
printf '%s\n' "${pat_block//__NUGET_NAMESPACE__/}" > "$tmp/pat-nons.zsh"
wrappers="$tmp/wrappers.zsh"
extra_env=()

# Claude Code's shell snapshot drops functions whose names start with _, so a wrapper calling one fails in the ! and
# Bash-tool shells.
check "the wrappers and the PAT block call no _-prefixed function" "" \
    "$(grep -oE '^[[:space:]]+_[[:alnum:]_-]+' "$tmp/wrappers.zsh" "$tmp/pat.zsh" | tr -d '[:space:]' || true)"
check "all five functions are extracted" "5" "$(grep -cE '^claude[a-z-]*\(\) \{$' "$tmp/wrappers.zsh" || true)"
check "both organisation IDs are hydrated into the wrappers" "1 1 0" \
    "$(grep -c "'org-work'" "$wrappers" || true) $(grep -c "'org-personal'" "$wrappers" || true) $(
        grep -c '__CLAUDE_' "$wrappers" || true)"
check "the NuGet PAT export block is extracted" "1" "$(grep -c 'envchain testns env' "$tmp/pat.zsh" || true)"
check "the wrappers never mention tmux" "0" "$(grep -c tmux "$wrappers" || true)"

# sign_in <dir> <org>: sign <dir> in to <org>; an empty <org> signs it out.
sign_in() {
    if [[ -n "$2" ]]; then
        printf '%s\n' "$2" > "$1/org"
    else
        rm -f "$1/org"
    fi
}

# reset_sign_ins: each directory signed in to its own account, and the stale directory to a third.
reset_sign_ins() {
    mkdir -p "$personal_dir"
    sign_in "$work_dir" org-work
    sign_in "$personal_dir" org-personal
    sign_in "$stale_dir" org-stale
}

# run_wrapper <function> [arg...]: run <function> from $wrappers under `env -i` and zsh -f, so the runner's own
# environment (CLAUDECODE, a real *_NUGET_PAT) cannot leak in. The parent holds a stale CLAUDE_CONFIG_DIR, as a shell
# that exported one by hand would, a hand-set NuGet PAT, as every shell does, and the agent socket; extra_env adds
# more. Leaves claude's calls, latest argv and environment, envchain's calls, the wrapper's stderr and its exit status
# in $tmp/out.
run_wrapper() {
    rm -f "$tmp/out/"*
    # shellcheck disable=SC2016 # $1, $@ and $? expand in the zsh child
    env -i HOME="$home" PATH="$tmp/bin:$PATH" WRAPPER_TEST_OUT="$tmp/out" CLAUDE_CONFIG_DIR="$stale_dir" \
        TEST_NUGET_PAT=hand-set SSH_AUTH_SOCK=/agent.sock \
        ${extra_env[@]+"${extra_env[@]}"} \
        zsh -f -c 'source "$1"; shift; "$@"; print -rn -- $? > "$WRAPPER_TEST_OUT/rc"' \
        _ "$wrappers" "$@" > /dev/null 2> "$tmp/out/stderr" || true
}

# result <file>: print a file under $tmp/out, or <missing>.
result() {
    if [[ -f "$tmp/out/$1" ]]; then cat "$tmp/out/$1"; else printf '<missing>'; fi
}

# envval <name>: print the value claude saw for <name>, or <missing> when claude did not run.
envval() {
    if [[ -f "$tmp/out/claude-env" ]]; then sed -n "s/^$1=//p" "$tmp/out/claude-env"; else printf '<missing>'; fi
}

# stderr_has <text>: print 1 when the wrapper's stderr holds <text>, else 0.
stderr_has() {
    if grep -qF -- "$1" "$tmp/out/stderr"; then printf 1; else printf 0; fi
}

# shellcheck disable=SC2016 # the literal $(id) checks that an argument is never evaluated
args=(--resume abc --fork-session -n "two words" "semi;colon" "it's" '$(id)')
want_args=$(printf '%s\n' "${args[@]}")
exclude=--exclude-dynamic-system-prompt-sections
# An interactive and a print or background run get the same flags.
work_flags=$(printf '%s\n' --model opus "$exclude")
work_line="--model opus $exclude"
personal_flags=$work_flags
personal_line=$work_line
reset_sign_ins

# --- claude(): the work account in ~/.claude
run_wrapper claude
check "claude, no arguments: claude gets only the wrapper's flags" "$work_flags" "$(result claude-argv)"
check "claude, no arguments: one account check, then the launch" "auth status"$'\n'"$work_line" \
    "$(result claude-calls)"
check "claude, no arguments: status zero and nothing on stderr" "0 " "$(result rc) $(result stderr)"

run_wrapper claude "${args[@]}"
check "claude, eight arguments: claude gets each argument intact" \
    "$work_flags"$'\n'"$want_args" "$(result claude-argv)"

run_wrapper claude -n logs
check "claude, a subcommand name as an option value: still gets the wrapper's flags" \
    "$work_flags"$'\n'-n$'\n'logs "$(result claude-argv)"

wrong=()
for sub in agents attach auth auto-mode doctor gateway import install kill logs mcp plugin plugins purge respawn rm \
    setup-token stop ultrareview update upgrade; do
    run_wrapper claude "$sub" abc
    if [[ "$(result claude-calls)" != "$sub abc" || "$(envval CLAUDE_CONFIG_DIR)" != "<unset>" ]]; then
        wrong+=("$sub")
    fi
done
check "claude, each subcommand first: one call with only its own arguments, in ~/.claude" "" "${wrong[*]}"

wrong=()
for flag in -h --help -v --version; do
    run_wrapper claude --resume abc "$flag"
    if [[ "$(result claude-calls)" != "--resume abc $flag" ]]; then
        wrong+=("$flag")
    fi
done
check "claude, help or version anywhere: one call with only its own arguments" "" "${wrong[*]}"

wrong=()
for flag in -p --print --bg --background; do
    run_wrapper claude --resume abc "$flag"
    if [[ "$(result claude-argv)" != "$work_flags"$'\n'--resume$'\n'abc$'\n'"$flag" ]]; then
        wrong+=("$flag")
    fi
done
check "claude, print or background anywhere: runs with the wrapper's flags" "" "${wrong[*]}"

run_wrapper claude --resume abc
check "claude, interactive: a stale CLAUDE_CONFIG_DIR is dropped" "<unset>" "$(envval CLAUDE_CONFIG_DIR)"
check "claude, interactive: no envchain call" "<missing>" "$(result envchain-calls)"
check "claude, interactive: the shell's NuGet PAT reaches claude" "hand-set" "$(envval TEST_NUGET_PAT)"
check "claude, interactive: the launch line carries the inline flags" "1" "$(envval CLAUDE_CODE_NO_FLICKER)"
check "claude, interactive: the agent socket is stripped" "<unset>" "$(envval SSH_AUTH_SOCK)"
check "claude, interactive: starts in the caller's directory" "$caller_physical" "$(result claude-cwd)"

run_wrapper claude -p "say ok"
check "claude -p: the wrapper's flags and the prompt intact" "$work_flags"$'\n'-p$'\n'"say ok" "$(result claude-argv)"
check "claude -p: carries the inline flags, without the agent socket" "1 <unset>" \
    "$(envval CLAUDE_CODE_NO_FLICKER) $(envval SSH_AUTH_SOCK)"


# --- claude(): the account check
sign_in "$work_dir" org-personal
for flags in "--resume abc" "-p ok"; do
    # shellcheck disable=SC2086 # split into the wrapper's arguments on purpose
    run_wrapper claude $flags
    check "claude $flags, ~/.claude signed in to another organisation: refuses before any launch" "auth status 1" \
        "$(result claude-calls) $(result rc)"
    check "claude $flags, another organisation: names both organisations and the remedy" "1 1 1" \
        "$(stderr_has 'organisation org-personal') $(stderr_has 'expected org-work') $(
            stderr_has "run 'claude auth login'")"
done
run_wrapper claude auth status
check "claude auth status, another organisation: a bare call still runs" "auth status 0" \
    "$(result claude-calls) $(result rc)"

sign_in "$work_dir" ""
extra_env=(WRAPPER_TEST_LOGIN_ORG=org-work)
run_wrapper claude -p "say ok"
check "claude -p, signed out: signs in, checks the account, then launches" \
    "auth status"$'\n'"auth login"$'\n'"auth status"$'\n'"$work_line -p say ok" "$(result claude-calls)"
check "claude -p, signed out: says a sign-in is needed" "1" "$(stderr_has 'sign-in required')"

sign_in "$work_dir" ""
extra_env=(WRAPPER_TEST_LOGIN_ORG=org-personal)
run_wrapper claude -p "say ok"
check "claude -p, signed out, then signed in to another organisation: refuses" \
    "auth status"$'\n'"auth login"$'\n'"auth status 1" "$(result claude-calls) $(result rc)"

sign_in "$work_dir" ""
extra_env=()
run_wrapper claude -p "say ok"
check "claude -p, signed out and the sign-in fails: no launch, status non-zero" \
    "auth status"$'\n'"auth login 1" "$(result claude-calls) $(result rc)"

sign_in "$work_dir" org-work
extra_env=(WRAPPER_TEST_STATUS_RAW="Logged in as someone")
run_wrapper claude --resume abc
check "claude, a status with no organisation: launches" "$work_flags"$'\n'--resume$'\n'abc "$(result claude-argv)"
check "claude, a status with no organisation: warns that the account is unchecked" "1" \
    "$(stderr_has 'the account is not checked')"
extra_env=()

# With no organisation ID hydrated (the public seeds), any account passes but a failed sign-in still stops the launch.
wrappers="$tmp/wrappers-noid.zsh"
sign_in "$work_dir" org-anything
run_wrapper claude --resume abc
check "claude, no organisation ID configured: any account launches, silently" \
    "auth status"$'\n'"$work_line --resume abc 0 " "$(result claude-calls) $(result rc) $(result stderr)"
sign_in "$work_dir" ""
run_wrapper claude --resume abc
check "claude, no organisation ID configured, sign-in fails: no launch" \
    "auth status"$'\n'"auth login 1" "$(result claude-calls) $(result rc)"
sign_in "$personal_dir" org-anything
run_wrapper claude-personal --resume abc
check "claude-personal, no organisation ID configured: any account launches" \
    "auth status"$'\n'"$personal_line --resume abc 0" "$(result claude-calls) $(result rc)"
wrappers="$tmp/wrappers.zsh"
reset_sign_ins

extra_env=(CLAUDECODE=1)
sign_in "$work_dir" org-personal
run_wrapper claude --resume abc
check "claude inside Claude Code: the plain binary, one call, no account check" "--resume abc" \
    "$(result claude-calls)"
check "claude inside Claude Code: the session's own config directory" "$stale_dir" "$(envval CLAUDE_CONFIG_DIR)"
check "claude inside Claude Code: no envchain" "<missing>" "$(result envchain-calls)"
extra_env=()
reset_sign_ins

# --- claude-personal(): the personal account in ~/.claude-personal
run_wrapper claude-personal "${args[@]}"
check "claude-personal, eight arguments: claude gets each argument intact" \
    "$personal_flags"$'\n'"$want_args" "$(result claude-argv)"
check "claude-personal, eight arguments: its own config directory, over a stale one" "$personal_dir" \
    "$(envval CLAUDE_CONFIG_DIR)"
check "claude-personal, eight arguments: status zero and nothing on stderr" "0 " "$(result rc) $(result stderr)"

run_wrapper claude-personal --resume abc
check "claude-personal, interactive: one account check, then the launch" \
    "auth status"$'\n'"$personal_line --resume abc" "$(result claude-calls)"
check "claude-personal, interactive: a hand-set NuGet PAT reaches claude" "hand-set" "$(envval TEST_NUGET_PAT)"
check "claude-personal, interactive: the launch line carries the inline flags" "1" "$(envval CLAUDE_CODE_NO_FLICKER)"
check "claude-personal, interactive: the agent socket is stripped" "<unset>" "$(envval SSH_AUTH_SOCK)"
check "claude-personal, interactive: starts in the caller's directory" "$caller_physical" "$(result claude-cwd)"

run_wrapper claude-personal --resume abc -p "say ok"
check "claude-personal -p: claude gets the wrapper's flags and each argument" \
    "$personal_flags"$'\n'--resume$'\n'abc$'\n'-p$'\n'"say ok" "$(result claude-argv)"
check "claude-personal -p: its own config directory" "$personal_dir" "$(envval CLAUDE_CONFIG_DIR)"

run_wrapper claude-personal mcp list
check "claude-personal mcp list: one call with only its own arguments" "mcp list" "$(result claude-calls)"
check "claude-personal mcp list: its own config directory" "$personal_dir" "$(envval CLAUDE_CONFIG_DIR)"


sign_in "$personal_dir" org-work
run_wrapper claude-personal --resume abc
check "claude-personal, signed in to the work organisation: refuses before any launch" "auth status 1" \
    "$(result claude-calls) $(result rc)"
check "claude-personal, the work organisation: names both organisations and the remedy" "1 1 1" \
    "$(stderr_has 'organisation org-work') $(stderr_has 'expected org-personal') $(
        stderr_has "run 'claude-personal auth login'")"

sign_in "$personal_dir" ""
extra_env=(WRAPPER_TEST_LOGIN_ORG=org-personal)
run_wrapper claude-personal -p "say ok"
check "claude-personal -p, signed out: signs in, checks the account, then launches" \
    "auth status"$'\n'"auth login"$'\n'"auth status"$'\n'"$personal_line -p say ok" "$(result claude-calls)"
check "claude-personal -p, signed out: the sign-in lands in its own directory, not ~/.claude" \
    "org-personal org-work" "$(cat "$personal_dir/org") $(cat "$work_dir/org")"
extra_env=()

cd "$home"
run_wrapper claude-personal --resume abc
check "claude-personal in the home directory: warns that the work settings apply as project settings" "1 1" \
    "$(stderr_has 'started in the home directory') $(stderr_has 'settings.json is read as project')"
check "claude-personal in the home directory: still launches, after the account check" \
    "auth status"$'\n'"$personal_line --resume abc 0" "$(result claude-calls) $(result rc)"
run_wrapper claude-personal mcp list
check "claude-personal mcp list in the home directory: a bare call is not warned" "mcp list 0 " \
    "$(result claude-calls) $(result rc) $(result stderr)"
run_wrapper claude --resume abc
check "claude in the home directory: no warning, ~/.claude is its own account's" "0 " \
    "$(result rc) $(result stderr)"
mkdir -p "$home/sub"
cd "$home/sub"
run_wrapper claude-personal --resume abc
check "claude-personal below the home directory: no warning" "0 " "$(result rc) $(result stderr)"
cd "$caller"

rm -rf "$personal_dir"
for flags in "--resume abc" "-p ok" "auth login"; do
    # shellcheck disable=SC2086 # split into the wrapper's arguments on purpose
    run_wrapper claude-personal $flags
    check "claude-personal $flags, no ~/.claude-personal: refuses without running claude" "<missing> 1" \
        "$(result claude-calls) $(result rc)"
    check "claude-personal $flags, no ~/.claude-personal: names the remedy" "1 1" \
        "$(stderr_has 'mkdir -m 700 ~/.claude-personal') $(stderr_has 'apply-settings.sh')"
done
check "claude-personal, no ~/.claude-personal: the directory is not created" "0" \
    "$(find "$home" -name .claude-personal | wc -l | tr -d '[:space:]')"
reset_sign_ins

extra_env=(CLAUDECODE=1)
rm -rf "$personal_dir"
run_wrapper claude-personal --resume abc
check "claude-personal inside Claude Code: the plain binary, one call, no account or directory check" \
    "--resume abc" "$(result claude-calls)"
check "claude-personal inside Claude Code: the session's own config directory" "$stale_dir" \
    "$(envval CLAUDE_CONFIG_DIR)"
extra_env=()
reset_sign_ins

# --- .zshrc holds no Bedrock launch path; every shell gets the NuGet PAT
zshrc="$repo_root/zsh/.zshrc.tmpl"
check ".zshrc names no Bedrock environment, work settings layer, SSO preflight or strip list" "0" \
    "$(grep -cE 'claudeenv|BEDROCK|settings\.work\.json|aws-sso-preflight|claude-work-vars' "$zshrc" || true)"
check ".zshrc takes each organisation ID from config.env, once" "1 1" \
    "$(grep -c '__CLAUDE_WORK_ORG_ID__' "$zshrc" || true) $(grep -c '__CLAUDE_PERSONAL_ORG_ID__' "$zshrc" || true)"
check "hydrate.sh substitutes both organisation IDs" "2" \
    "$(grep -cE '__CLAUDE_(WORK|PERSONAL)_ORG_ID__/\$\{CLAUDE_(WORK|PERSONAL)_ORG_ID:-\}' "$repo_root/hydrate.sh" ||
        true)"
check ".zshrc exports the NuGet PAT from envchain, quoted" "1 0" \
    "$(grep -cE 'envchain __NUGET_NAMESPACE__ env' "$zshrc" || true) $(grep -cF 'export $(envchain' "$zshrc" || true)"
check ".zshrc wraps no dotnet or jb in envchain" "0" \
    "$(grep -cE '^(dotnet|jb)\(\) \{|^    (dotnet|jb)\(\) \{' "$zshrc" || true)"
check ".zshrc takes AWS_REGION from config.env" "1" \
    "$(grep -cxF "export AWS_REGION='__AWS_REGION__'" "$zshrc" || true)"
check "the Bedrock environment template is gone" "<absent>" \
    "$(if [[ -e "$repo_root/zsh/.claudeenv.tmpl" ]]; then printf present; else printf '<absent>'; fi)"

# --- the NuGet PAT export block
# Its stub prints a PAT with a space in its value, a second PAT, and two lines that are not PATs.
mkdir -p "$tmp/pat-ok" "$tmp/pat-fail"
cat > "$tmp/pat-ok/envchain" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$WRAPPER_TEST_OUT/envchain-calls"
printf '%s\n' 'FX_NUGET_PAT=a b' 'OTHER=x' 'NOT_A_PAT=y_NUGET_PAT=z' 'SECOND_NUGET_PAT=c'
EOF
# A locked keychain or a missing namespace: complains on stderr and fails.
cat > "$tmp/pat-fail/envchain" <<'EOF'
#!/usr/bin/env bash
echo 'envchain: keychain locked' >&2
exit 1
EOF
chmod +x "$tmp/pat-ok/envchain" "$tmp/pat-fail/envchain"

# run_pat_block <stub dir> <file>: source the PAT block under `env -i` and zsh -f, then print the exported lines that
# mention a PAT (the child's environment, as `env` shows it), whether OTHER is set and whether `line` is still a
# parameter.
run_pat_block() {
    rm -f "$tmp/out/"*
    # shellcheck disable=SC2016 # the expansions run in the zsh child
    env -i HOME="$home" PATH="$1:$PATH" WRAPPER_TEST_OUT="$tmp/out" \
        zsh -f -c 'source "$1"; print -rn -- "${(j:|:)${(f)"$(command env | grep _NUGET_PAT= | sort)"}}"
            print -rn -- " ${+OTHER} ${+parameters[line]}"' _ "$2" 2> "$tmp/out/stderr"
}

got=$(run_pat_block "$tmp/pat-ok" "$tmp/pat.zsh")
check "PAT block: every *_NUGET_PAT exported (FX_NUGET_PAT as one word), nothing else, no loop variable left" \
    "FX_NUGET_PAT=a b|SECOND_NUGET_PAT=c 0 0" "$got"
check "PAT block: asks envchain for the namespace's environment" "testns env" "$(result envchain-calls)"
check "PAT block: no output on a healthy start" "" "$(result stderr)"

got=$(run_pat_block "$tmp/pat-fail" "$tmp/pat.zsh")
check "PAT block, envchain fails: nothing exported, no loop variable left" " 0 0" "$got"
check "PAT block, envchain fails: the shell starts silently" "" "$(result stderr)"

got=$(run_pat_block "$tmp/pat-ok" "$tmp/pat-nons.zsh")
check "PAT block, no namespace: envchain is not called and nothing is exported" " 0 0" "$got"
check "PAT block, no namespace: no envchain call" "<missing>" "$(result envchain-calls)"

echo "-----"
echo "passed: $passes  failed: $failures"
[[ "$failures" -eq 0 ]]
