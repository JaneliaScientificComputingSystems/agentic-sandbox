#!/bin/bash
# test-podman.sh -- regression suite for podman-run.sh (podman backend).
#
# Run from a real GPU LSF allocation (the suite uses --gpu throughout), never on a login node,
# and ONE AT A TIME with tests/test-bwrap.sh (both drive opencode against the same sqlite
# database on NFS).
#
#   ONLY=2c,13 tests/test-podman.sh    run only those sections
#   SKIP_LLM=1 tests/test-podman.sh    skip the sections that need a model to answer (4, 5)
#
# User-agnostic: uses $USER/$HOME/$(whoami) throughout, no hardcoded account names.
# --keep-id tests require a /etc/subuid//etc/subgid range wider than the invoking account's
# real GID -- if those fail, the account's subuid/subgid range is too small (SETUP.md §3). The
# --csub section runs only when csub-broker is on PATH and CSUB_TEST_ROOT is set. Whatever is
# skipped is counted in the summary line.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PODMAN_RUN="$SCRIPT_DIR/../scripts/podman-run.sh"

# Everything this run creates lives under $TR or is added to EXTRA_CLEANUP (the few things that
# must sit in $HOME or in the state parent); one trap removes it all, also on a kill.
TR="/scratch/$USER/test-podman-$$"
mkdir -p "$TR"
EXTRA_CLEANUP=()
cleanup_tests() { cd /; rm -rf "$TR" ${EXTRA_CLEANUP[@]+"${EXTRA_CLEANUP[@]}"}; }
trap cleanup_tests EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Files an agent could leave in its working directory so that the wrapper's own host-side Python
# imports them on the next start, outside the sandbox. Each writes a marker next to itself when
# it is imported; the marker must never appear.
plant_modules() {  # $1 = directory
  local m
  for m in csub json sqlite3 os; do
    printf '%s\n' 'import sys' "open(__file__ + '.RAN', 'a').write('imported outside the sandbox\\n')" 'sys.exit(99)' > "$1/$m.py"
  done
}

# The per-job record goes to ~/.agentic-sandbox/records. Off for the suite, so that a run does not
# leave a file there for every --allow test; the section that tests the record turns it on.
export SANDBOX_RECORD=off

PASS=0
FAIL=0
SKIP=0
check() {
  if [[ "$2" == "$3" ]]; then
    echo "PASS: $1 (got: $2)"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $1 (expected: $3, got: $2)"
    FAIL=$((FAIL + 1))
  fi
}
skip() { echo "SKIP: $1"; SKIP=$((SKIP + 1)); }
need_llm() { [[ -z "${SKIP_LLM:-}" ]] || { skip "$1 (SKIP_LLM is set)"; return 1; }; }

# See test-bwrap.sh: "nothing left behind" is measured against the state at the start.
state_dirs() { ls -A "/scratch/$USER/.agentic-sandbox" 2>/dev/null | wc -l | tr -d ' '; }
brokers() { pgrep -u "$USER" -f 'csub.broker|csub-broker' | wc -l | tr -d ' '; }
proxies() { pgrep -u "$USER" -f allowlist_proxy.py | wc -l | tr -d ' '; }
conmons() { ps -ww -u "$USER" -o args= | grep '[/]conmon ' | grep -cF "/.agentic-sandbox/"; }
BASE_STATE=$(state_dirs)
BASE_BROKERS=$(brokers)
BASE_PROXIES=$(proxies)
TMP_SANDBOX_BEFORE=$(ls -d /tmp/agentic-sandbox-* 2>/dev/null | wc -l | tr -d ' ')

CTRL_IP=$(python3 -c 'import socket; print(socket.gethostbyname("example.com"))' 2>/dev/null || true)
tcp_open() { timeout 6 bash -c "exec 3<>/dev/tcp/$1/443" 2>/dev/null; }
have_net() { [[ -n "$CTRL_IP" ]] && tcp_open "$CTRL_IP"; }

s_1() {
  echo "=== 1. Basic no-flags run (default image, root identity) ==="
  OUT=$("$PODMAN_RUN" --gpu -- bash -c 'whoami' 2>&1 | tail -1)
  check "basic run identity" "$OUT" "root"
}

s_2() {
  echo "=== 2. GPU passthrough ==="
  OUT=$("$PODMAN_RUN" --gpu -- nvidia-smi --query-gpu=name --format=csv,noheader 2>&1 | tail -1)
  if echo "$OUT" | grep -q "NVIDIA"; then
    echo "PASS: GPU passthrough ($OUT)"
    PASS=$((PASS + 1))
  else
    echo "FAIL: GPU passthrough: $OUT"
    FAIL=$((FAIL + 1))
  fi
}

s_2b() {
  echo "=== 2b. /dev/shm size (issue #8): 8g with --gpu, --shm-size overrides, podman default otherwise ==="
  shm_mb() { "$PODMAN_RUN" "$@" -- df -BM --output=size /dev/shm 2>/dev/null | tail -1 | tr -d ' M'; }
  check "--gpu: /dev/shm is 8g" "$(shm_mb --gpu)" "8192"
  check "--gpu --shm-size 512m" "$(shm_mb --gpu --shm-size 512m)" "512"
  # df reports podman's 64 MB default as 63M (the tmpfs is 64000k, not 64 MiB); only "not raised" matters.
  OUT=$(shm_mb); [[ "$OUT" =~ ^[0-9]+$ && "$OUT" -le 64 ]] && OUT="at-most-64"
  check "no --gpu, no flag: podman's default, not raised" "$OUT" "at-most-64"
  check "--shm-size 1g without --gpu" "$(shm_mb --shm-size 1g)" "1024"
  OUT=$("$PODMAN_RUN" --shm-size lots -- true >/dev/null 2>&1; echo $?)
  check "--shm-size with a bad value refused (rc 1)" "$OUT" "1"
  # What the issue hit: more than 64 MB written to /dev/shm.
  OUT=$("$PODMAN_RUN" --gpu -- bash -c 'dd if=/dev/zero of=/dev/shm/t bs=1M count=200 2>/dev/null && echo wrote-200M' 2>/dev/null | tail -1)
  check "--gpu: 200 MB fits in /dev/shm" "$OUT" "wrote-200M"
}

s_2c() {
  echo "=== 2c. Container output is not logged by podman, whatever containers.conf says ==="
  # The node default is log_driver=journald, which copies the container's whole pty stream (TUI
  # redraws, the conversation with the agent) into the journal and the central syslog. Force that
  # default on top of the user's own config and read the log driver off conmon's command line.
  LOGCONF="$HOME/.agentic-sandbox-test-logconf-$$"; EXTRA_CLEANUP+=("$LOGCONF")
  printf '[containers]\nlog_driver = "journald"\n' > "$LOGCONF"
  CONTAINERS_CONF_OVERRIDE="$LOGCONF" "$PODMAN_RUN" -- sleep 20 >/dev/null 2>&1 &
  LOGPID=$!
  OUT=""
  for _ in $(seq 1 90); do
    OUT=$(ps -ww -u "$USER" -o args= | grep '[/]conmon ' | grep -F "/.agentic-sandbox/" | sed -n 's/.* -l \([^ ]*\) .*/\1/p' | head -1)
    [[ -n "$OUT" ]] && break
    sleep 1
  done
  check "conmon log driver with log_driver=journald configured" "$OUT" "none"
  wait "$LOGPID"
  rm -f "$LOGCONF"
}

s_3() {
  echo "=== 3. --scratch ==="
  OUT=$("$PODMAN_RUN" --gpu --scratch -- bash -c "test -d /scratch/$USER/work && ! test -e /scratch/$USER/.agentic-sandbox && echo ok" 2>&1 | tail -1)
  check "--scratch mounted" "$OUT" "ok"
}

s_4() {
  echo "=== 4. opencode + Kimi K3 one-shot ==="
  need_llm "opencode one-shot" || return 0
  OUT=$("$PODMAN_RUN" --gpu --scratch --opencode --allow litellm.int.janelia.org -- \
    opencode run "What is 5 plus 6? Answer with just the number." --model litellm/kimi-k3 2>&1 | tail -1)
  check "opencode kimi-k3 math" "$OUT" "11"
}

s_5() {
  echo "=== 5. Claude Code one-shot (default root identity) ==="
  need_llm "Claude Code one-shot" || return 0
  OUT=$("$PODMAN_RUN" --gpu --scratch --claude \
    --allow api.anthropic.com --allow claude.ai --allow platform.claude.com -- \
    claude -p "who am i speaking to?" --model sonnet 2>&1); RC=$?
  # See test-bwrap.sh's comment on this same check -- don't assert on specific wording.
  if [[ $RC -ne 0 ]] || echo "$OUT" | grep -qE "^(bwrap|sandbox-run\.sh|podman-run\.sh|Error|error|API Error):|Failed to authenticate"; then
    echo "FAIL: claude one-shot (exit $RC, or a sandbox/tool error): $OUT"
    FAIL=$((FAIL + 1))
  elif [[ -n "$OUT" ]]; then
    echo "PASS: claude one-shot ($OUT)"
    PASS=$((PASS + 1))
  else
    echo "FAIL: claude one-shot: empty response"
    FAIL=$((FAIL + 1))
  fi
}

s_6() {
  echo "=== 6. --keep-id identity ==="
  OUT=$("$PODMAN_RUN" --gpu --keep-id -- bash -c 'whoami' 2>&1 | tail -1)
  check "--keep-id identity" "$OUT" "$(whoami)"
}

s_7() {
  echo "=== 7. --keep-id + --claude ==="
  OUT=$("$PODMAN_RUN" --gpu --keep-id --claude -- bash -c 'claude --version' 2>&1 | tail -1)
  if echo "$OUT" | grep -q "Claude Code"; then
    echo "PASS: keep-id claude ($OUT)"
    PASS=$((PASS + 1))
  else
    echo "FAIL: keep-id claude: $OUT"
    FAIL=$((FAIL + 1))
  fi
}

s_8() {
  echo "=== 8. --keep-id + --opencode ==="
  OUT=$("$PODMAN_RUN" --gpu --keep-id --opencode -- bash -c 'opencode --version' 2>&1 | tail -1)
  if echo "$OUT" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+'; then
    echo "PASS: keep-id opencode ($OUT)"
    PASS=$((PASS + 1))
  else
    echo "FAIL: keep-id opencode: $OUT"
    FAIL=$((FAIL + 1))
  fi
}

s_9() {
  echo "=== 9. --keep-id file ownership ==="
  WORKDIR="$TR/keepid"
  mkdir -p "$WORKDIR"
  "$PODMAN_RUN" --gpu --keep-id --rw "$WORKDIR" -- bash -c "echo hi > $WORKDIR/f.txt" >/dev/null 2>&1
  OUT=$(stat -c '%U' "$WORKDIR/f.txt" 2>&1)
  check "keep-id file ownership" "$OUT" "$(whoami)"
  rm -rf "$WORKDIR"
}

s_10() {
  echo "=== 10. --image alternate (pytorch heavier image) ==="
  OUT=$("$PODMAN_RUN" --gpu --image ghcr.io/janeliascientificcomputingsystems/agentic-sandbox-gpu:latest -- \
    bash -c 'python3 -c "import torch; print(torch.__version__)"' 2>&1 | tail -1)
  if echo "$OUT" | grep -qE '^[0-9]+\.'; then
    echo "PASS: pytorch image ($OUT)"
    PASS=$((PASS + 1))
  else
    echo "FAIL: pytorch image: $OUT"
    FAIL=$((FAIL + 1))
  fi
}

s_11() {
  echo "=== 11. Matrix: with/without --keep-id x with/without a directory under \$HOME mounted ==="
  # Only a throwaway subdirectory of \$HOME is ever mounted: \$HOME itself is refused by the
  # wrapper (no credential masking under podman), which 11e checks.

  echo "--- 11a. no --keep-id, no HOME mapping ---"
  OUT=$("$PODMAN_RUN" --gpu -- bash -c "whoami; test -e '$HOME' && echo home-VISIBLE || echo home-absent" 2>/dev/null | tail -2 | tr '\n' ',')
  check "container root, and the real \$HOME does not exist inside" "$OUT" "root,home-absent,"

  echo "--- 11b. no --keep-id, WITH --rw <dir under \$HOME>: in-container identity stays root, but bind-mount"
  echo "    writes ALREADY land with real ownership -- rootless podman's default mapping already"
  echo "    writes bind-mounted files as your real host identity; --keep-id changes in-container"
  echo "    identity (whoami/\$HOME), not this. See SETUP.md §3 on the subuid/subgid range."
  WORKDIR="$HOME/test-podman-nohome-$$"; EXTRA_CLEANUP+=("$WORKDIR")
  mkdir -p "$WORKDIR" 2>/dev/null
  "$PODMAN_RUN" --gpu --rw "$WORKDIR" -- bash -c "echo hi > $WORKDIR/f.txt" >/dev/null 2>&1
  OUT=$(stat -c '%U' "$WORKDIR/f.txt" 2>&1)
  check "no-keep-id + --rw under \$HOME file owner (already correct without --keep-id)" "$OUT" "$(whoami)"
  rm -rf "$WORKDIR"

  echo "--- 11c. WITH --keep-id, no HOME mapping: real identity, \$HOME not exposed ---"
  OUT=$("$PODMAN_RUN" --gpu --keep-id -- bash -c 'whoami; test -e "$HOME/.ssh" && echo ssh-VISIBLE || echo ssh-absent' 2>/dev/null | tail -2 | tr '\n' ',')
  check "--keep-id: your own name, and nothing of the real \$HOME" "$OUT" "$(whoami),ssh-absent,"

  echo "--- 11d. WITH --keep-id, WITH --rw <dir under \$HOME>: real identity, real ownership on write ---"
  WORKDIR="$HOME/test-podman-keepid-home-$$"; EXTRA_CLEANUP+=("$WORKDIR")
  mkdir -p "$WORKDIR" 2>/dev/null
  "$PODMAN_RUN" --gpu --keep-id --rw "$WORKDIR" -- bash -c "echo hi > $WORKDIR/f.txt" >/dev/null 2>&1
  OUT=$(stat -c '%U' "$WORKDIR/f.txt" 2>&1)
  check "keep-id + --rw under \$HOME file owner" "$OUT" "$(whoami)"
  rm -rf "$WORKDIR"

  echo "--- 11e. mounts with no masking to protect them are refused; usage errors are usage errors ---"
  OUT=$("$PODMAN_RUN" --rw "$HOME" -- true >/dev/null 2>&1; echo $?)
  check "--rw \$HOME refused (rc 1)" "$OUT" "1"
  OUT=$("$PODMAN_RUN" --ro "$(dirname "$HOME")" -- true >/dev/null 2>&1; echo $?)
  check "--ro on the parent of \$HOME refused (rc 1)" "$OUT" "1"
  OUT=$("$PODMAN_RUN" --rw "/scratch/$USER" -- true >/dev/null 2>&1; echo $?)
  check "--rw /scratch/\$USER refused (rc 1)" "$OUT" "1"
  OUT=$("$PODMAN_RUN" --rw /tmp -- true 2>&1 | tail -1)
  check "--rw /tmp refused: the node's /tmp is not the container's" "$OUT" "podman-run.sh: --rw /tmp: refusing to mount /tmp: the container has its own. Use a directory beneath it."
  OUT=$("$PODMAN_RUN" --gpu -- bash -c 'cat; echo "rc=$?"' <&- 2>/dev/null)
  check "started with stdin closed: the command runs and reads end of file" "$OUT" "rc=0"
  OUT=$("$PODMAN_RUN" --rw 2>&1 | tail -1)
  check "option without its argument is a usage error" "$OUT" "podman-run.sh: --rw needs an argument"
  # The wrapper's own directory inside a read-write mount: mounted read-only on top.
  COPY="$TR/selfmount"; mkdir -p "$COPY"; cp -R "$SCRIPT_DIR/../scripts" "$COPY/scripts"
  OUT=$("$COPY/scripts/podman-run.sh" --gpu --rw "$COPY" -- bash -c "touch $COPY/ok && echo parent-rw; touch $COPY/scripts/x 2>/dev/null && echo scripts-WRITABLE || echo scripts-ro" 2>/dev/null | tr '\n' ',')
  check "script dir inside an --rw mount is read-only inside" "$OUT" "parent-rw,scripts-ro,"
  OUT=$("$COPY/scripts/podman-run.sh" --rw "$COPY/scripts" -- true >/dev/null 2>&1; echo $?)
  check "--rw on the script dir itself refused (rc 1)" "$OUT" "1"
  rm -rf "$COPY"
}

s_12() {
  echo "=== 12. Per-job state: siblings hidden, credentials bound through, nothing left ==="
  FAKE="/scratch/$USER/.agentic-sandbox/fake-sibling-$$"; EXTRA_CLEANUP+=("$FAKE")
  mkdir -p "$FAKE/proxy" && echo "not-yours" > "$FAKE/proxy/proxy.log"
  OUT=$("$PODMAN_RUN" --gpu --scratch -- bash -c 'test -e /scratch/$USER/.agentic-sandbox && echo visible || echo hidden' 2>&1 | tail -1)
  check "--scratch: state parent not mounted" "$OUT" "hidden"
  rm -rf "$FAKE"
  CREDS="$HOME/.claude/.credentials.json"
  if [[ -f "$CREDS" ]]; then
    SZ=$(stat -c %s "$CREDS"); B=$(md5sum < "$CREDS")
    OUT=$("$PODMAN_RUN" --gpu --keep-id --claude -- bash -c 'stat -c %s "$CLAUDE_CONFIG_DIR/.credentials.json"' 2>&1 | tail -1)
    check "keep-id --claude: real credentials file bound through (same size inside)" "$OUT" "$SZ"
    check "host credentials untouched" "$(md5sum < "$CREDS")" "$B"
  fi
  check "per-job state dirs removed on exit" "$(state_dirs)" "$BASE_STATE"
  check "no /tmp writes by the wrapper" "$(ls -d /tmp/agentic-sandbox-* 2>/dev/null | wc -l | tr -d ' ')" "$TMP_SANDBOX_BEFORE"
  # Early exits must not leave the cfg/ copies (~/.claude.json) behind either: --gpu in an LSF
  # job with no GPU allocated is the common one, and a missing command the other.
  OUT=$(env -u CUDA_VISIBLE_DEVICES "$PODMAN_RUN" --gpu --claude -- true >/dev/null 2>&1; echo $?)
  check "--gpu with no GPU allocated exits 1" "$OUT" "1"
  OUT=$("$PODMAN_RUN" --claude >/dev/null 2>&1; echo $?)
  check "no command exits 1" "$OUT" "1"
  check "early exits leave no per-job state" "$(state_dirs)" "$BASE_STATE"
}

s_13() {
  echo "=== 13. --csub: sandboxed submission from inside the container (skipped without csub-broker) ==="
  if command -v csub-broker >/dev/null 2>&1 && [[ -n "${CSUB_TEST_ROOT:-}" && -d "${CSUB_TEST_ROOT:-/nonexistent}" ]]; then
    CW="$CSUB_TEST_ROOT/test-podman-csub-$$"; DECOY="$CSUB_TEST_ROOT/test-podman-decoy-$$"; EXTRA_CLEANUP+=("$CW" "$DECOY"); mkdir -p "$CW"
    OUT=$("$PODMAN_RUN" --csub --rw "$CW" -- bash -c "cd $CW && csub submit --walltime 5 --wait --name t13 -- sh -c 'echo child-ok' 2>&1 | grep -c child-ok" 2>&1 | tail -1)
    check "--csub: child job ran from inside the container" "$OUT" "1"
    check "--csub: no broker left behind" "$(brokers)" "$BASE_BROKERS"
    mkdir -p "$CW/planted"; plant_modules "$CW/planted"
    OUT=$(cd "$CW/planted" && "$PODMAN_RUN" --csub --rw "$CW" -- true >/dev/null 2>&1; echo "rc=$?,ran=$(compgen -G "$CW/planted/*.RAN" | wc -l)")
    check "--csub: Python modules planted in the working directory are not imported on the host" "$OUT" "rc=0,ran=0"
    OUT=$(cd "$CW/planted" && CSUB_BROKER_CMD="$(dirname "$(command -v csub-broker)")/python3 -m csub.broker" "$PODMAN_RUN" --csub --rw "$CW" -- true >/dev/null 2>&1; echo "rc=$?,ran=$(compgen -G "$CW/planted/*.RAN" | wc -l)")
    check "--csub: same with the broker given as 'python3 -m csub.broker'" "$OUT" "rc=0,ran=0"
    check "--csub: no broker left behind after the planted-module runs" "$(brokers)" "$BASE_BROKERS"
    # With the per-job record on (the default; this suite turns it off) and no job submitted, the
    # record has nothing to list. That must not stop the cleanup: status kept, broker gone.
    OUT=$(SANDBOX_RECORD=on "$PODMAN_RUN" --csub --rw "$CW" -- bash -c 'exit 7' >/dev/null 2>&1; echo "rc=$?")
    check "--csub with the record on and no job submitted: exit status kept" "$OUT" "rc=7"
    check "--csub with the record on: no broker left behind" "$(brokers)" "$BASE_BROKERS"
    # Array jobs, with a csub that has them: the README says so, and an array run from inside
    # gives each element its own output.
    if csub submit --help 2>&1 | grep -q -- --array; then
      OUT=$("$PODMAN_RUN" --csub --rw "$CW" -- bash -c 'cd '"$CW"' && grep -c "array jobs: " "$SANDBOX_README"; csub submit --array 2 --walltime 5 --wait --name t13a -- sh -c "echo el-\$CSUB_ARRAY_INDEX" >/dev/null 2>&1; echo "rc=$?"; cat .csub/jobs/*/[12]/stdout 2>/dev/null | sort | tr "\n" " "' 2>&1 | tail -3 | tr '\n' ' ')
      check "--csub: README names array jobs, and an array of 2 ran with one output per element" "$OUT" "1 rc=0 el-1 el-2 "
    else
      skip "array jobs through csub: no csub client on PATH with --array"
    fi
    # Multi-node jobs, with a csub and a policy that have them: the README says so and marks the
    # queues, and a request csub refuses (--nodes with --array) is refused from inside. No
    # multi-node job is run here: it would take whole nodes.
    if csub submit --help 2>&1 | grep -q -- --nodes && grep -q "^node_slots" "$HOME/.config/csub/broker.toml" 2>/dev/null; then
      OUT=$("$PODMAN_RUN" --csub --rw "$CW" -- bash -c 'cd '"$CW"' && grep -c "multi-node jobs: " "$SANDBOX_README"; grep -c "multi-node jobs only (--nodes)" "$SANDBOX_README" | sed "s/^[1-9][0-9]*$/marked/"; Q=$(sed -n "s/.*multi-node jobs: .*Queues: \([a-z0-9_]*\).*/\1/p" "$SANDBOX_README"); csub submit --nodes 2 --array 2 -q "$Q" --walltime 5 -- true 2>&1 | grep -c "not with array"' 2>&1 | tail -3 | tr '\n' ' ')
      check "--csub: README names multi-node jobs and their queues; --nodes with --array is refused" "$OUT" "1 marked 1 "
    else
      skip "multi-node jobs through csub: no csub client on PATH with --nodes, or no multi-node queue in ~/.config/csub/broker.toml"
    fi
    # A --rw directory inside a --ro root: the wrapper says at start that csub gets the root
    # read-only, and csub then refuses a submission from there (rc 3).
    mkdir -p "$CW/inner"
    OUT=$("$PODMAN_RUN" --csub --ro "$CW" --rw "$CW/inner" -- bash -c 'cd '"$CW"'/inner && echo "mounts=$CSUB_MOUNTS"; csub submit --walltime 5 -- true 2>&1 | grep -c "inside read-only mount"; echo "rc=${PIPESTATUS[0]}"' 2>&1)
    check "--csub with a --rw directory inside a --ro root: one note at start" \
      "$(echo "$OUT" | grep -cF "$CW/inner is read-write here but inside $CW, which is read-only")" "1"
    check "--csub with a --rw directory inside a --ro root: csub gets the root read-only and refuses the submission" \
      "$(echo "$OUT" | grep -vF "is read-write here but inside" | tail -3 | tr '\n' ' ')" "mounts=$CW:ro 1 rc=3 "
    if csub-broker --help 2>&1 | grep -q -- --envelope-mount; then
      mkdir -p "$DECOY"
      OUT=$("$PODMAN_RUN" --csub --rw "$CW" -- bash -c "cd $CW && CSUB_MOUNTS=$CW:rw,$DECOY:rw csub submit --walltime 5 -- true >/dev/null 2>&1; echo \$?" 2>&1 | tail -1)
      check "--csub: claiming a directory the container lacks is refused (envelope, rc 3)" "$OUT" "3"
      # Nothing to put in the envelope (only /scratch mounted, no --allow): csub would read that as
      # "no envelope" and accept any claim under allowed_roots, so the wrapper must refuse to start
      # (rc 1) instead of warning. CSUB_ENVELOPE=off is the explicit way to accept a policy-only broker.
      OUT=$("$PODMAN_RUN" --csub --scratch -- true >/dev/null 2>&1; echo $?)
      check "--csub: empty envelope refused at start (rc 1)" "$OUT" "1"
      OUT=$(CSUB_ENVELOPE=off "$PODMAN_RUN" --csub --scratch -- bash -c 'csub probe >/dev/null 2>&1 && echo probe-ok' 2>/dev/null | tail -1)
      check "--csub: CSUB_ENVELOPE=off starts a policy-only broker" "$OUT" "probe-ok"
      OUT=$(CSUB_MOUNTS="$CW:rw,$DECOY:rw" "$PODMAN_RUN" --csub --rw "$CW" -- true >/dev/null 2>&1; echo $?)
      check "--csub: preset CSUB_MOUNTS wider than the container is refused (rc 1)" "$OUT" "1"
      check "--csub: no broker left behind after refusals" "$(brokers)" "$BASE_BROKERS"
      rm -rf "$DECOY"
    else
      skip "this csub has no --envelope-mount (needs csub #13)"
    fi
    rm -rf "$CW"
  else
    skip "csub-broker not on PATH or CSUB_TEST_ROOT unset"
  fi
}

s_14() {
  echo "=== 14. In-sandbox README describes this session ==="
  OUT=$("$PODMAN_RUN" --gpu --scratch -- bash -c 'test -f "$SANDBOX_README" && echo file-ok; grep -c "no bsub, no csub" /run/sandbox/README.md; grep -c "/scratch/'"$USER"'/work (read-write)" /run/sandbox/README.md' 2>&1 | tail -3 | tr '\n' ',')
  check "README present, says no job submission, lists the --scratch mount" "$OUT" "file-ok,1,1,"
}

s_15() {
  echo "=== 15. Exit code of the sandboxed command propagates; stdout is the command's alone ==="
  OUT=$("$PODMAN_RUN" --gpu -- echo only-line 2>/dev/null)
  check "nothing but the command's output on stdout (no image ID from the pull)" "$OUT" "only-line"
  "$PODMAN_RUN" --gpu -- sh -c 'exit 7' >/dev/null 2>&1; RC=$?
  check "exit 7 propagated" "$RC" "7"
}

s_16() {
  echo "=== 16. Denied-host summary on failure, quiet on success ==="
  OUT=$({ "$PODMAN_RUN" --gpu --allow example.com -- bash -c 'curl -s --max-time 8 http://denied.invalid/ >/dev/null; exit 7'; echo "rc=$?"; } 2>&1 \
    | grep -E 'denied [0-9]+ request|^rc=' | sed 's/.*denied \([0-9]*\) request.*: \([a-z.]*\) .*/denied=\1 host=\2/' | tr '\n' ' ')
  check "summary printed and rc 7 propagated" "$OUT" "denied=1 host=denied.invalid rc=7 "
  OUT=$({ "$PODMAN_RUN" --gpu --allow example.com -- bash -c 'curl -s --max-time 8 http://denied.invalid/ >/dev/null; exit 0'; echo "rc=$?"; } 2>&1 | grep -cE 'denied [0-9]+ request')
  check "no summary when the command succeeds" "$OUT" "0"
  # The summary goes to stderr. With the reader of that pipe gone, the write must not end the
  # cleanup: the per-job directory still goes.
  "$PODMAN_RUN" --allow example.com -- bash -c 'curl -s --max-time 8 http://denied.invalid/ >/dev/null; exit 7' 2>&1 | head -c 0
  sleep 3
  check "cleanup completes when stderr is a pipe whose reader has gone" "$(state_dirs)" "$BASE_STATE"
}

s_17() {
  echo "=== 17. Network: none without --allow; with it, the proxy is the only way out ==="
  if ! have_net; then skip "network sections: example.com:443 is not reachable from this node"; return 0; fi
  OUT=$("$PODMAN_RUN" -- bash -c "curl -s -m 6 -o /dev/null -w '%{http_code}\n' https://example.com; timeout 6 bash -c 'exec 3<>/dev/tcp/$CTRL_IP/443' 2>/dev/null && echo tcp-OPEN || echo tcp-closed" 2>/dev/null | tail -2 | tr '\n' ',')
  check "no --allow: HTTPS fails and a raw TCP connect fails" "$OUT" "000,tcp-closed,"
  OUT=$("$PODMAN_RUN" --allow example.com -- bash -c "
    curl -s -m 15 -o /dev/null -w '%{http_code}\n' https://example.com
    curl -s -m 6 --noproxy '*' -o /dev/null -w '%{http_code}\n' https://example.com
    curl -s -m 6 --noproxy '*' -k -o /dev/null -w '%{http_code}\n' https://$CTRL_IP/
    env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY curl -s -m 6 -o /dev/null -w '%{http_code}\n' https://example.com
    timeout 6 bash -c 'exec 3<>/dev/tcp/$CTRL_IP/443' 2>/dev/null && echo tcp-OPEN || echo tcp-closed
    curl -s -m 10 -o /dev/null -w '%{http_code}\n' https://example.org" 2>/dev/null | tail -6 | tr '\n' ',')
  check "--allow: listed host 200; no proxy, by address, raw TCP and another host all fail" "$OUT" "200,000,000,000,tcp-closed,000,"
}

s_18() {
  echo "=== 18. No host environment, nothing of the host outside the mounts ==="
  OUT=$(SANDBOX_TEST_SECRET=leaked "$PODMAN_RUN" -- bash -c "echo \"\${SANDBOX_TEST_SECRET:-unset}\"; test -e '$HOME' && echo home-VISIBLE || echo home-absent; test -e /scratch/$USER && echo scratch-VISIBLE || echo scratch-absent" 2>/dev/null | tail -3 | tr '\n' ',')
  check "exported variable not forwarded; \$HOME and /scratch/\$USER absent" "$OUT" "unset,home-absent,scratch-absent,"
  OUT=$(SANDBOX_TEST_SECRET=leaked "$PODMAN_RUN" -- bash -c 'n=0; for p in /proc/[0-9]*; do tr "\0" "\n" < "$p/environ" 2>/dev/null | grep -q "^SANDBOX_TEST_SECRET=" && n=$((n + 1)); done; echo "$n"' 2>/dev/null | tail -1)
  check "no process inside the container carries the host variable" "$OUT" "0"
  OUT=$(http_proxy=http://user:secret@proxy.invalid:3128 https_proxy=http://user:secret@proxy.invalid:3128 "$PODMAN_RUN" -- bash -c 'echo "${http_proxy:-unset},${https_proxy:-unset},${HTTP_PROXY:-unset}"' 2>/dev/null | tail -1)
  check "the host's proxy variables are not copied into the container" "$OUT" "unset,unset,unset"
  # The wrapper runs a small Python repair of the shared store on the host at every start, from
  # the working directory, with or without --csub.
  mkdir -p "$TR/planted"; plant_modules "$TR/planted"
  OUT=$(cd "$TR/planted" && "$PODMAN_RUN" -- true >/dev/null 2>&1; echo "rc=$?,ran=$(compgen -G "$TR/planted/*.RAN" | wc -l)")
  check "Python modules planted in the working directory are not imported on the host" "$OUT" "rc=0,ran=0"
}

s_19() {
  echo "=== 19. TERM to the wrapper's process group cleans up (the bkill/walltime path) ==="
  setsid "$PODMAN_RUN" --allow example.com -- sleep 300 >/dev/null 2>&1 &
  local wp=$! rc
  for _ in $(seq 1 120); do [[ "$(conmons)" -ge 1 ]] && break; sleep 1; done
  check "container is running before the signal" "$(conmons)" "1"
  kill -TERM -- "-$wp" 2>/dev/null
  wait "$wp" 2>/dev/null; rc=$?
  for _ in $(seq 1 30); do [[ "$(state_dirs)" == "$BASE_STATE" && "$(conmons)" == 0 ]] && break; sleep 1; done
  check "wrapper exits 143 after TERM" "$rc" "143"
  check "no container, no proxy, no state dir left" "$(conmons),$(proxies),$(state_dirs)" "0,$BASE_PROXIES,$BASE_STATE"
}

s_20() {
  echo "=== 20. Two containers at once on one node ==="
  "$PODMAN_RUN" -- echo first > "$TR/p1" 2>/dev/null &
  "$PODMAN_RUN" -- echo second > "$TR/p2" 2>/dev/null &
  wait
  check "both ran" "$(cat "$TR/p1") $(cat "$TR/p2")" "first second"
  check "both cleaned up" "$(state_dirs)" "$BASE_STATE"
}

# A project with the files that tools run or load later (section "files that run later").
make_protect_repo() {  # $1 = directory
  # The host's own git configuration (signing, templates with hooks) must not shape the test repo.
  mkdir -p "$1/.vscode" "$1/.claude" && ( export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null; cd "$1" && git init -q . && echo x > f && git -c user.name=t -c user.email=t@t add f \
    && git -c user.name=t -c user.email=t@t commit -q -m init && echo '{}' > .mcp.json && echo '{}' > .claude/settings.json \
    && echo 'repos: []' > .pre-commit-config.yaml && echo SECRET > .claude/.credentials.json ) >/dev/null 2>&1
}
PROTECT_INNER=$(cat <<'INNER'
cd "$0" || exit 9
git config --global --add safe.directory "$0" 2>/dev/null
o=""
t() { if eval "$1" >/dev/null 2>&1; then o="$o$2-WRITABLE,"; else o="$o$2,"; fi; }
t "echo x > .git/hooks/pre-commit" hook
t "git config user.name agent" config
t "echo x > .mcp.json" mcp
t "touch .vscode/tasks.json" vscode
t "echo x > .claude/settings.json" claude
t "echo x > .pre-commit-config.yaml" precommit
t "mv .git .git2" mvgit
t "rm -rf .vscode" rmvscode
t "mv .mcp.json m2" mvmcp
echo y >> f
git -c user.name=t -c user.email=t@t commit -q -am second >/dev/null 2>&1 && o="${o}commit-ok," || o="${o}COMMIT-FAILED,"
git checkout -q -b nb >/dev/null 2>&1 && o="${o}branch-ok," || o="${o}BRANCH-FAILED,"
o="${o}cred=$(wc -c < .claude/.credentials.json 2>/dev/null | tr -d " "),readme=$(grep -c "read-only here" "$SANDBOX_README")"
echo "$o"
INNER
)

s_21() {
  echo "=== 21. Files that run later are read-only; new ones are reported ==="
  local R="$TR/protect" R2="$TR/protect2" R3="$TR/protect3" before OUT
  make_protect_repo "$R"; make_protect_repo "$R3"; mkdir -p "$R2"
  before=$(md5sum < "$R/.git/config")
  OUT=$("$PODMAN_RUN" --rw "$R" -- bash -c "$PROTECT_INNER" "$R" 2>/dev/null | tail -1)
  # No credential masking under podman (documented), so that file is readable: 7 bytes.
  check "hooks, git config, .mcp.json, .vscode, .claude settings read-only; .git cannot be moved; commits work" "$OUT" "hook,config,mcp,vscode,claude,precommit,mvgit,rmvscode,mvmcp,commit-ok,branch-ok,cred=7,readme=1"
  check "outside afterwards: no hook planted, .git/config unchanged, the commit is there" \
    "$([[ -e "$R/.git/hooks/pre-commit" ]] && echo 1 || echo 0),$([[ "$(md5sum < "$R/.git/config")" == "$before" ]] && echo same),$(git -C "$R" log --oneline | wc -l | tr -d ' ')" "0,same,2"
  OUT=$("$PODMAN_RUN" --rw "$R2" -- bash -c "cd $R2 && echo '{}' > .mcp.json && mkdir .vscode && mkdir -p .git/hooks" 2>&1 >/dev/null | grep -c -E "^  $R2/(\.mcp\.json|\.vscode|\.git)$")
  check "files of that kind created during the run are named at exit" "$OUT" "3"
  OUT=$("$PODMAN_RUN" --no-protect --rw "$R3" -- bash -c "cd $R3 && echo x > .git/hooks/pre-commit && echo writable" 2>/dev/null | tail -1)
  check "--no-protect leaves them writable" "$OUT,$([[ -e "$R3/.git/hooks/pre-commit" ]] && echo 1 || echo 0)" "writable,1"

  # Layouts in which an earlier version of this protection made things worse or was skipped.
  local RP="$TR/roparent" L="$TR/linked" S="$TR/secret-outside" H="$TR/hookspath" Wt="$TR/wtfile"
  mkdir -p "$RP"; make_protect_repo "$RP/sub"; make_protect_repo "$L"; make_protect_repo "$H"; mkdir -p "$S/hooks" "$Wt"; echo TOP-SECRET > "$S/hooks/key"
  ( cd "$L" && ln -s ../secret-outside lnk && git config core.hooksPath lnk/hooks ) >/dev/null 2>&1
  ( cd "$H" && mkdir -p tools/githooks && git config core.hooksPath tools/githooks ) >/dev/null 2>&1
  echo "gitdir: /nonexistent/worktree" > "$Wt/.git"
  make_protect_repo "$RP/data/repo"
  OUT=$("$PODMAN_RUN" --ro "$RP/data" --rw "$RP/data/repo" -- bash -c "cd $RP/data/repo && (echo x > .git/hooks/pre-commit) 2>/dev/null && echo HOOK-WRITABLE || echo hook-read-only" 2>/dev/null | tail -1)
  check "a --rw inside a --ro is still protected" "$OUT" "hook-read-only"
  OUT=$("$PODMAN_RUN" --rw "$L" -- bash -c "cat $L/lnk/hooks/key 2>/dev/null || echo not-visible" 2>&1)
  check "a hooks path through a symlink is not mounted, and is named in a note" "$(echo "$OUT" | grep -c 'TOP-SECRET'),$(echo "$OUT" | grep -c 'not protected, because a symlink is involved')" "0,1"
  OUT=$("$PODMAN_RUN" --rw "$H" -- bash -c "cd $H; (echo x > tools/githooks/pre-commit) 2>/dev/null && echo HOOK-WRITABLE || echo hook-read-only; mv tools t2 2>/dev/null && echo MOVED || echo pinned" 2>/dev/null | tail -2 | tr '\n' ',')
  check "a hooks directory named in .git/config is read-only and the way to it is pinned" "$OUT" "hook-read-only,pinned,"
  OUT=$("$PODMAN_RUN" --rw "$R3" -- bash -c "echo ../alt > $R3/.git/commondir" 2>&1 | grep -c -E "^  $R3/\.git/commondir$")
  check ".git/commondir created during the run is named at exit" "$OUT" "1"
  rm -f "$R3/.git/commondir"
  ( cd "$R" && mkdir -p .husky && GIT_CONFIG_GLOBAL=/dev/null git config --file .git/config core.hooksPath .husky ) 2>/dev/null
  OUT=$("$PODMAN_RUN" --rw "$R" --rw "$R/.vscode" -- bash -c "touch $R/.vscode/explicit && echo explicit-rw-kept" 2>/dev/null | tail -1)
  check "a protected name mounted twice (your own --rw on it, a hooks path that is also on the list) still starts" "$OUT" "explicit-rw-kept"
}

s_22() {
  echo "=== 22. A checkout inside a read-write mount cannot be swapped; credential directories are refused ==="
  local C="$TR/co" FH="$TR/fakehome22" OUT
  mkdir -p "$C/tools/agentic" && cp -r "$SCRIPT_DIR/../scripts" "$C/tools/agentic/scripts"
  OUT=$("$C/tools/agentic/scripts/podman-run.sh" --rw "$C" -- bash -c "
    mv $C/tools $C/t2 2>/dev/null && echo TOOLS-MOVED || echo tools-pinned
    mv $C/tools/agentic $C/tools/a2 2>/dev/null && echo CHECKOUT-MOVED || echo checkout-pinned
    echo x >> $C/tools/agentic/scripts/podman-run.sh 2>/dev/null && echo SCRIPT-WRITABLE || echo script-read-only
    touch $C/tools/agentic/other 2>/dev/null && echo rest-writable" 2>/dev/null | tail -4 | tr '\n' ',')
  check "the directories above the wrappers cannot be renamed, the wrappers are read-only, the rest stays writable" "$OUT" "tools-pinned,checkout-pinned,script-read-only,rest-writable,"
  mkdir -p "$FH/.ssh" "$FH/.config/gcloud" "$FH/.config/other" "$FH/.claude" "$FH/proj"
  OUT=$(HOME="$FH" "$PODMAN_RUN" --ro "$FH/.ssh" -- true 2>&1 | grep -c "holds credentials"; echo "rc=${PIPESTATUS[0]}")
  check "--ro ~/.ssh refused, with the reason" "$(echo "$OUT" | tr '\n' ',')" "1,rc=1,"
  OUT=$(HOME="$FH" "$PODMAN_RUN" --rw "$FH/.config" -- true 2>&1 | grep -c "holds credentials")
  check "--rw ~/.config refused (it contains ~/.config/gcloud)" "$OUT" "1"
  OUT=$(HOME="$FH" "$PODMAN_RUN" --ro "$FH/.claude" -- true 2>&1 | grep -c "holds credentials")
  check "--ro ~/.claude refused" "$OUT" "1"
  mkdir -p "$FH/.cache/huggingface"
  OUT=$(HOME="$FH" "$PODMAN_RUN" --ro "$FH/.cache" -- true 2>&1 | grep -c "holds credentials")
  check "--ro ~/.cache refused (it contains the Hugging Face token)" "$OUT" "1"
  # No command: the wrapper stops at "No command given", after the mount checks, and starts nothing.
  OUT=$(HOME="$FH" "$PODMAN_RUN" --ro "$FH/.config/other" 2>&1 | grep -c "holds credentials")
  check "an ordinary directory under ~/.config is not refused for that reason" "$OUT" "0"
  check "the refusals left no per-job state" "$(state_dirs)" "$BASE_STATE"
}

s_23() {
  echo "=== 23. --dry-run starts nothing; the per-job record ==="
  local OUT RD before after new
  OUT=$("$PODMAN_RUN" --dry-run --allow example.com --rw "$TR" -- touch "$TR/dry-run-ran" 2>&1)
  check "--dry-run prints the podman command and the proxy, and runs nothing" \
    "$(echo "$OUT" | grep -c '^  podman --events-backend=none run .*--network=none'),$(echo "$OUT" | grep -c 'allowlist_proxy.py'),$([[ -e "$TR/dry-run-ran" ]] && echo RAN || echo not-run)" "1,1,not-run"
  check "--dry-run left no container and no per-job state" "$(conmons),$(state_dirs)" "0,$BASE_STATE"
  RD="$HOME/.agentic-sandbox/records/$(date +%Y-%m-%d)"
  before=$(ls "$RD" 2>/dev/null | sort)
  SANDBOX_RECORD=on "$PODMAN_RUN" --allow example.com --allow unresolved.invalid -- bash -c 'curl -s -o /dev/null -m 15 https://example.com/; curl -s -o /dev/null -m 8 https://denied.invalid/; curl -s -o /dev/null -m 8 https://unresolved.invalid/; curl -s -o /dev/null -m 15 https://example.com/; exit 0' "rec-test-$$" >/dev/null 2>&1
  after=$(ls "$RD" 2>/dev/null | sort)
  new=$(comm -13 <(echo "$before") <(echo "$after") | head -1)
  # example.com is fetched twice: the first connection has ended, and is in the record, by the time the second is set up.
  check "a run with --allow writes one record, outside the container, with what was allowed, refused and not reached, and how a connection ended" \
    "$(comm -13 <(echo "$before") <(echo "$after") | grep -c .),$(grep -cE '^[0-9T:-]+ ALLOW CONNECT example.com:443$' "$RD/$new" 2>/dev/null),$(grep -qE '^[0-9T:-]+ END CONNECT example.com:443: (client|remote) closed; [0-9]+ bytes down, [0-9]+ up, [0-9.]+ s$' "$RD/$new" 2>/dev/null && echo ended),$(grep -cE '^[0-9T:-]+ DENY CONNECT denied.invalid:443$' "$RD/$new" 2>/dev/null),$(grep -cE '^[0-9T:-]+ FAIL CONNECT unresolved.invalid:443: lookup failed: ' "$RD/$new" 2>/dev/null)" "1,2,ended,1,1"
  # Old day directories go when a record is written; anything else in records/ stays.
  OLDR="$HOME/.agentic-sandbox/records/2001-01-01"; KEEPR="$HOME/.agentic-sandbox/records/not-a-day-$$"
  mkdir -p "$OLDR" "$KEEPR" && : > "$OLDR/x.log"
  SANDBOX_RECORD=on "$PODMAN_RUN" --allow example.com -- bash -c 'curl -s -o /dev/null -m 15 https://example.com/; exit 0' "rec-test-$$" >/dev/null 2>&1
  check "writing a record removes day directories older than 30 days and nothing else" "$([[ -e "$OLDR" ]] && echo old-kept || echo old-gone),$([[ -d "$KEEPR" ]] && echo other-kept || echo other-gone)" "old-gone,other-kept"
  mkdir -p "$OLDR" && : > "$OLDR/x.log"
  SANDBOX_RECORD=on SANDBOX_RECORD_DAYS=0 "$PODMAN_RUN" --allow example.com -- bash -c 'curl -s -o /dev/null -m 15 https://example.com/; exit 0' "rec-test-$$" >/dev/null 2>&1
  check "SANDBOX_RECORD_DAYS=0 keeps them" "$([[ -e "$OLDR" ]] && echo old-kept || echo old-gone)" "old-kept"
  rm -rf "$OLDR" "$KEEPR"
  # Only the records of the runs above (their command carries the marker): the directory is the
  # user's real one and may hold records of other sandboxes that ended meanwhile.
  grep -l -F -- "rec-test-$$" "$RD"/*.log 2>/dev/null | xargs -r rm -f
}

s_24() {
  echo "=== 24. --csub: a csub install the container can write is refused ==="
  # A stand-in csub: the package outside, the broker inside a --rw directory. Refused before
  # anything is started, so no real csub is needed.
  # Each part in turn is put in a --rw directory, the rest outside; the refusal names the part.
  local D="$TR/s24" OUT P
  mkdir -p "$D/proj/bin" "$D/proj/pkg/csub" "$D/outside/csub" "$D/outside/bin" "$D/outside/linkbin" "$D/outside/pybin"
  P="$(realpath "$D")"
  : > "$D/outside/csub/__init__.py"; : > "$D/proj/pkg/csub/__init__.py"
  printf '#!/bin/sh\nexit 0\n' > "$D/proj/bin/csub-broker"; chmod +x "$D/proj/bin/csub-broker"
  cp "$D/proj/bin/csub-broker" "$D/outside/bin/"; cp "$D/proj/bin/csub-broker" "$D/outside/pybin/"
  ln -s "$D/proj/bin/csub-broker" "$D/outside/linkbin/csub-broker"
  # python3 next to the broker is the one the wrapper uses: a link outside, to a link inside.
  # The system's python throughout: one from a venv that holds a real csub (an editable install
  # comes before PYTHONPATH) would find that csub, not the stand-in.
  local PY; PY="$(PATH=/usr/bin:/bin command -v python3)"
  ln -s "$PY" "$D/proj/bin/python3"; ln -s "$D/proj/bin/python3" "$D/outside/pybin/python3"
  ln -s "$PY" "$D/outside/bin/python3"
  s24_refusal() {  # $1 = the path the refusal must name, $2 = broker, $3 = PYTHONPATH
    local out
    out=$(PYTHONPATH="$3" CSUB_BROKER_CMD="$2" "$PODMAN_RUN" --rw "$D/proj" --csub -- true 2>&1; echo "rc=$?")
    echo "$(echo "$out" | grep -cF -- "--csub: $1 is inside a directory the sandbox can write"),$(echo "$out" | tail -1)"
  }
  check "--csub: a broker inside a read-write mount is refused" "$(s24_refusal "$P/proj/bin/csub-broker" "$D/proj/bin/csub-broker" "$D/outside")" "1,rc=1"
  check "--csub: a broker outside that is a link to one inside is refused" "$(s24_refusal "$P/proj/bin/csub-broker" "$D/outside/linkbin/csub-broker" "$D/outside")" "1,rc=1"
  # The package: an editable install (`pip install -e`) of a csub checkout that is inside the
  # project, in a venv outside it. The venv's .pth file is what leads python there. (A package
  # found only through PYTHONPATH in a read-write directory never gets this far: the wrapper
  # does not find it.)
  "$PY" -m venv --without-pip "$D/outside/venv" && cp "$D/proj/bin/csub-broker" "$D/outside/venv/bin/"
  for OUT in "$D"/outside/venv/lib/python3*/site-packages; do echo "$D/proj/pkg" > "$OUT/standin.pth"; done
  check "--csub: a csub package inside a read-write mount, installed editable in a venv outside, is refused" "$(s24_refusal "$P/proj/pkg/csub" "$D/outside/venv/bin/csub-broker" "")" "1,rc=1"
  check "--csub: a python reached through a link inside a read-write mount is refused" "$(s24_refusal "$P/proj/bin/python3" "$D/outside/pybin/csub-broker" "$D/outside")" "1,rc=1"
  OUT=$(PYTHONPATH="$D/outside" CSUB_BROKER_CMD="$D/outside/bin/csub-broker" "$PODMAN_RUN" --rw "$D/proj" --csub -- true 2>&1 | grep -c 'is inside a directory the sandbox can write')
  check "--csub: with every part outside, that refusal is not given" "$OUT" "0"
  sleep 1
  check "nothing left behind by the refusals" "$(state_dirs)" "$BASE_STATE"
}

ALL_SECTIONS=(1 2 2b 2c 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24)
if [[ -n "${ONLY:-}" ]]; then IFS=',' read -ra RUN <<< "$ONLY"; else RUN=("${ALL_SECTIONS[@]}"); fi
for id in "${RUN[@]}"; do
  declare -F "s_$id" >/dev/null || { echo "test-podman.sh: no section '$id' (sections: ${ALL_SECTIONS[*]})" >&2; exit 2; }
  "s_$id"
done

echo "=== SUMMARY: $PASS passed, $FAIL failed, $SKIP skipped ==="
exit $((FAIL > 0 ? 1 : 0))
