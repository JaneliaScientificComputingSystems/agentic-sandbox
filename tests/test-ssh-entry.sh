#!/bin/bash
# Tests for the login-node half of scripts/ssh-entry.sh. Needs no cluster and no LSF: a stand-in
# bsub, first on PATH, writes down what it is given and starts nothing. This covers the
# refusals and the job that is submitted (bsub's options, the command for the compute node),
# not the job itself: the compute-node half runs the wrappers, which have their own suites.
#
#   bash tests/test-ssh-entry.sh
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../scripts/ssh-entry.sh"
SCRIPTS="$(cd "$HERE/../scripts" && pwd)"
T="$(cd "$(mktemp -d)" && pwd -P)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home/proj" "$T/proj" "$T/pro j" "$T/bin" "$T/link" "$T/conf"
ARGS="$T/args"
PASS=0 FAIL=0

# One argument per line, then the agent's command as the job would find it in its environment.
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$@" > "$BSUB_ARGS"' 'echo "env-command=${AGENT_SSH_COMMAND:-}" >> "$BSUB_ARGS"' > "$T/bin/bsub"
chmod +x "$T/bin/bsub"

# run COMMAND-THE-AGENT-SENT script-and-arguments...
run() {
  local cmd="$1"; shift
  rm -f "$ARGS"
  env -i HOME="$T/home" PATH="$T/bin:/usr/bin:/bin" BSUB_ARGS="$ARGS" SSH_ORIGINAL_COMMAND="$cmd" "$@" </dev/null
}
ok()  { PASS=$((PASS+1)); echo "ok    $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL  $1"; }
# The command for the compute node is bsub's last argument.
inner() { grep -v '^env-command=' "$ARGS" | tail -1; }
has_arg()   { if grep -qxF -- "$2" "$ARGS"; then ok "$1"; else bad "$1 (no argument: $2)"; fi; }
inner_is()  { if [[ "$(inner)" == "$2" ]]; then ok "$1"; else bad "$1 (expected: $2, got: $(inner))"; fi; }
refuses() { # refuses NAME EXPECTED-TEXT arguments of ssh-entry.sh...
  local name="$1" want="$2" msg; shift 2
  if msg=$(run "echo hi" "$SCRIPT" "$@" 2>&1); then bad "$name (was accepted)"; return; fi
  [[ "$msg" == *"$want"* ]] || { bad "$name (message: $msg)"; return; }
  [[ ! -e "$ARGS" ]] || { bad "$name (bsub was started)"; return; }
  ok "$name"
}

# --- 1. a command: an interactive job without a pty, the defaults, the command in the environment
if run "echo hi" "$SCRIPT" --project "$T/proj" >"$T/log" 2>&1; then ok "1 submits"; else bad "1 submits: $(cat "$T/log")"; fi
has_arg  "1 no pty for a command" "-I"
has_arg  "1 one slot by default"  "1"
has_arg  "1 240 minutes by default" "240"
inner_is "1 the command for the node" "$SCRIPTS/ssh-entry.sh --inner --project $T/proj -- "
has_arg  "1 the agent's command travels in the environment" "env-command=echo hi"
if grep -q -- '^-q$\|^-gpu$' "$ARGS"; then bad "1 no queue and no GPU unless asked"; else ok "1 no queue and no GPU unless asked"; fi

# --- 2. the agent's command never reaches bsub's command line
run 'echo $(id); touch /tmp/x' "$SCRIPT" --project "$T/proj" >/dev/null 2>&1
if grep -v '^env-command=' "$ARGS" | grep -q 'touch\|id)'; then bad "2 the command is not among bsub's arguments"; else ok "2 the command is not among bsub's arguments"; fi
has_arg "2 it is in the environment, unchanged" 'env-command=echo $(id); touch /tmp/x'

# --- 3. started through a symlink: the node gets the real scripts directory
ln -s "$SCRIPT" "$T/link/ssh-entry.sh"
if run "echo hi" "$T/link/ssh-entry.sh" --project "$T/proj" >/dev/null 2>&1; then ok "3 works through a symlink"; else bad "3 works through a symlink"; fi
inner_is "3 the node is given the real file, not the link" "$SCRIPTS/ssh-entry.sh --inner --project $T/proj -- "

# --- 4. options
run "echo hi" "$SCRIPT" --project "$T/proj" --queue gpu_l4 --slots 8 --gpus 2 --walltime 30 -- --allow pypi.org >/dev/null 2>&1
has_arg  "4 queue"    "gpu_l4"
has_arg  "4 slots"    "8"
has_arg  "4 walltime" "30"
has_arg  "4 GPUs for the job" "num=2"
inner_is "4 wrapper options pass through, and --gpus adds --gpu" "$SCRIPTS/ssh-entry.sh --inner --project $T/proj -- --allow pypi.org --gpu "
run "echo hi" "$SCRIPT" --project "$T/proj" --podman -- --image foo >/dev/null 2>&1
inner_is "4 --podman reaches the node" "$SCRIPTS/ssh-entry.sh --inner --project $T/proj --podman -- --image foo "
: > "$T/conf/policy.toml"
run "echo hi" "$SCRIPT" --project "$T/proj" --csub-policy "$T/conf/policy.toml" >/dev/null 2>&1
inner_is "4 --csub-policy reaches the node and adds --csub" "$SCRIPTS/ssh-entry.sh --inner --project $T/proj --csub-policy $T/conf/policy.toml -- --csub "
run "echo hi" "$SCRIPT" --project "$T/pro j" >/dev/null 2>&1
inner_is "4 a project path with a space is quoted for the node's shell" "$SCRIPTS/ssh-entry.sh --inner --project $T/pro\\ j -- "

# --- 5. refusals: nothing is submitted
refuses "5 no --project"                 "--project DIR is required"
refuses "5 a project that does not exist" "does not exist"          --project "$T/nothing"
refuses "5 the home directory"           "is your home directory"   --project "$T/home"
refuses "5 a directory inside the home"  "is your home directory"   --project "$T/home/proj"
refuses "5 a directory above the home"   "is your home directory"   --project "$T"
refuses "5 a queue that is not a name"   "not a queue name"         --project "$T/proj" --queue 'short;id'
refuses "5 slots that are not a number"  "take whole numbers"       --project "$T/proj" --slots many
refuses "5 an unknown option"            "unknown option"           --project "$T/proj" --login
refuses "5 an option without its value"  "needs an argument"        --project
: > "$T/proj/policy.toml"; ln -s "$T/conf/policy.toml" "$T/conf/link.toml"
refuses "5 a policy inside the project"  "must not be a symbolic link or inside the project" --project "$T/proj" --csub-policy "$T/proj/policy.toml"
refuses "5 a policy that is a symlink"   "must not be a symbolic link or inside the project" --project "$T/proj" --csub-policy "$T/conf/link.toml"
refuses "5 a policy with a relative path" "not a readable file with an absolute path"        --project "$T/proj" --csub-policy conf/policy.toml

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
