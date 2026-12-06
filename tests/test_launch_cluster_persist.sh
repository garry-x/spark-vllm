#!/bin/bash
# Exercise launch-cluster.sh --persist with fake Docker and SSH.
#
# The fake container command runs twice to model Docker's
# --restart=unless-stopped policy. The launch script must wait for the
# readiness marker, run once per container start, and exit with the script so
# Docker can recreate the process tree after a vLLM crash.

set -euo pipefail

PROJECT_DIR="$(dirname "$(dirname "$(realpath "$0")")")"
TMP_BASE="$(mktemp -d)"
CASE_DIR="$TMP_BASE/case"
FIXTURE_DIR="$CASE_DIR/project"
FAKE_BIN_DIR="$CASE_DIR/bin"
CONTAINER_DIR="$CASE_DIR/container"
COMMAND_LOG="$CASE_DIR/commands.log"
OUTPUT_LOG="$CASE_DIR/output.log"
LAUNCH_LOG="$CASE_DIR/launch.log"

cleanup() {
    local pid_file
    for pid_file in "$CONTAINER_DIR/pid" "$CONTAINER_DIR/supervisor.pid"; do
        [[ -f "$pid_file" ]] || continue
        kill "$(< "$pid_file")" 2>/dev/null || true
    done
    rm -rf "$TMP_BASE"
}
trap cleanup EXIT

fail() {
    echo "[FAIL] $*" >&2
    echo "--- launch output ---" >&2
    sed -n '1,200p' "$OUTPUT_LOG" >&2 2>/dev/null || true
    echo "--- command log ---" >&2
    sed -n '1,200p' "$COMMAND_LOG" >&2 2>/dev/null || true
    echo "--- container output ---" >&2
    sed -n '1,200p' "$CONTAINER_DIR/output.log" >&2 2>/dev/null || true
    exit 1
}

assert_contains() {
    grep -Fq -- "$2" "$1" || fail "Expected $1 to contain: $2"
}

assert_not_contains() {
    if grep -Fq -- "$2" "$1"; then
        fail "Expected $1 not to contain: $2"
    fi
}

mkdir -p "$FIXTURE_DIR" "$FAKE_BIN_DIR" "$CONTAINER_DIR/bin"
cp "$PROJECT_DIR/launch-cluster.sh" "$PROJECT_DIR/autodiscover.sh" "$FIXTURE_DIR/"
touch "$FIXTURE_DIR/test.env"
: > "$COMMAND_LOG"
: > "$OUTPUT_LOG"
: > "$LAUNCH_LOG"
: > "$CONTAINER_DIR/output.log"

cat > "$FIXTURE_DIR/launch.sh" <<'LAUNCH'
#!/bin/bash
echo "run $$" >> "$LAUNCH_LOG"
exit 0
LAUNCH
chmod +x "$FIXTURE_DIR/launch.sh"

# Speed up the launcher's own sleeps without affecting the test supervisor.
cat > "$FAKE_BIN_DIR/sleep" <<'SLEEP'
#!/bin/bash
/bin/sleep 0.02
SLEEP
chmod +x "$FAKE_BIN_DIR/sleep"

ln -sf /bin/bash "$CONTAINER_DIR/bin/bash"
cat > "$CONTAINER_DIR/bin/sleep" <<'SLEEP'
#!/bin/bash
/bin/sleep 0.02
SLEEP
chmod +x "$CONTAINER_DIR/bin/sleep"

cat > "$FAKE_BIN_DIR/docker" <<'DOCKER'
#!/bin/bash
set -euo pipefail
echo "docker $*" >> "$COMMAND_LOG"

case "${1:-}" in
    ps)
        exit 0
        ;;
    container)
        # No pre-existing persist container.
        exit 1
        ;;
    image)
        echo sha256:test-image
        exit 0
        ;;
    run)
        shift
        while [[ $# -gt 0 && "$1" != "${TEST_IMAGE:?}" ]]; do
            shift
        done
        [[ $# -gt 0 ]] || { echo "image not found in docker run" >&2; exit 1; }
        shift
        [[ "${1:-}" == bash && "${2:-}" == -c && -n "${3:-}" ]] || {
            echo "persist container command is not bash -c" >&2
            exit 1
        }
        wrapper="$3"
        shift 3
        args=()
        local_arg=""
        for local_arg in "$@"; do
            local_arg="${local_arg//\/workspace\/exec-script.sh/$CONTAINER_DIR/exec-script.sh}"
            local_arg="${local_arg//\/workspace\/.vllm-spark-persist-ready/$CONTAINER_DIR/ready}"
            args+=("$local_arg")
        done
        (
            for run in 1 2; do
                PATH="$CONTAINER_DIR/bin:$PATH" bash -c "$wrapper" "${args[@]}" \
                    >> "$CONTAINER_DIR/output.log" 2>&1
                echo "$?" > "$CONTAINER_DIR/exit-$run"
                if [[ "$run" -eq 1 ]]; then
                    /bin/sleep 0.1
                fi
            done
        ) &
        echo "$!" > "$CONTAINER_DIR/supervisor.pid"
        exit 0
        ;;
    cp)
        [[ "${2:-}" == */* && "${3:-}" == *:/workspace/exec-script.sh ]] || {
            echo "unexpected docker cp: $*" >&2
            exit 1
        }
        /bin/cp "$2" "$CONTAINER_DIR/exec-script.sh"
        exit 0
        ;;
    exec)
        if [[ "$*" == *"mkdir -p /workspace"* ]]; then
            /bin/mkdir -p "$CONTAINER_DIR/workspace"
        elif [[ "$*" == *"chmod +x /workspace/exec-script.sh"* ]]; then
            /bin/chmod +x "$CONTAINER_DIR/exec-script.sh" 2>/dev/null || true
        elif [[ "$*" == *"touch /workspace/.vllm-spark-persist-ready"* ]]; then
            : > "$CONTAINER_DIR/ready"
        fi
        # A persist launch must not dispatch the launch script with docker exec -d.
        exit 0
        ;;
    stop)
        if [[ -f "$CONTAINER_DIR/supervisor.pid" ]]; then
            kill "$(< "$CONTAINER_DIR/supervisor.pid")" 2>/dev/null || true
        fi
        exit 0
        ;;
    rm)
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
DOCKER

cat > "$FAKE_BIN_DIR/ssh" <<'SSH'
#!/bin/bash
set -euo pipefail
echo "ssh $*" >> "$COMMAND_LOG"
exit 0
SSH
chmod +x "$FAKE_BIN_DIR/docker" "$FAKE_BIN_DIR/ssh"

(
    cd "$FIXTURE_DIR"
    export PATH="$FAKE_BIN_DIR:$PATH"
    export TEST_IMAGE="test-image"
    export CONTAINER_DIR COMMAND_LOG LAUNCH_LOG
    export LOCAL_IP="127.0.0.1"
    unset VLLM_SPARK_EXTRA_DOCKER_ARGS
    ./launch-cluster.sh --config "$FIXTURE_DIR/test.env" --solo --persist \
        --name persist_test --launch-script "$FIXTURE_DIR/launch.sh" \
        -t "$TEST_IMAGE" --no-cache-dirs --eth-if lo --ib-if lo
) > "$OUTPUT_LOG" 2>&1 || fail "persist launch failed"

for _ in $(seq 1 100); do
    [[ -f "$CONTAINER_DIR/exit-2" ]] && break
    /bin/sleep 0.05
done
[[ -f "$CONTAINER_DIR/exit-2" ]] || fail "persist wrapper did not finish two simulated container starts"

assert_contains "$COMMAND_LOG" "--restart=unless-stopped"
assert_not_contains "$COMMAND_LOG" " --rm "
assert_contains "$COMMAND_LOG" "vllm-spark-persist-ready"
assert_contains "$COMMAND_LOG" "exec bash"
assert_not_contains "$COMMAND_LOG" "docker exec -d"
assert_contains "$CONTAINER_DIR/output.log" "starting launch script"

[[ "$(< "$CONTAINER_DIR/exit-1")" == "0" ]] || fail "first container start exited non-zero"
[[ "$(< "$CONTAINER_DIR/exit-2")" == "0" ]] || fail "second container start exited non-zero"
[[ "$(wc -l < "$LAUNCH_LOG")" -eq 2 ]] || fail "expected the launch script to run once per container start"

echo "All persist launch tests passed."
