#!/usr/bin/env bash
# Usage: launch.sh --cwd DIR [--protect DIR]... <prompt_file> <vendors_yaml> <output_dir>
#
# Launches the configured panel calls in parallel through the shared vendors
# module. Outputs: <output_dir>/<panel-id>/out plus log/status/call.log files.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=panel-config.sh
. "$SCRIPT_DIR/panel-config.sh"

usage() {
  cat <<'USAGE'
Usage:
  scripts/launch.sh --cwd DIR [--protect DIR]... <prompt_file> <vendors_yaml> <output_dir>

Panel calls always run in path-based discovery mode with --yolo and --cwd so
each vendor reads the requested repo/source itself. Reviewed artifact bodies
must not be embedded in the prompt. There is no inline mode.

Options:
  --cwd DIR   Required repo/source root for reviewer tool access.
              PANEL_REVIEW_CWD in the environment is an equivalent explicit
              setting; --cwd wins when both are given.
  --protect DIR
              Extra path reviewers must not write to (repeatable). The
              reviewed root (the git worktree of --cwd, else --cwd) is always
              protected. PANEL_PROTECT_PATHS adds more, colon-separated.
  --repo      No-op kept for callers written against the two-mode launcher;
              path-based discovery is the only mode.
  -h, --help  Show this help
USAGE
}

die() {
  printf "launch.sh: %s\n" "$*" >&2
  exit 2
}

require_value() {
  local opt="$1"
  local value="${2-}"

  if [ -z "$value" ]; then
    die "$opt requires a value"
  fi
}

PANEL_REVIEW_CWD_VALUE="${PANEL_REVIEW_CWD:-}"
PANEL_REVIEW_GIT_GUARD=0
PANEL_REVIEW_GIT_ROOT=""
PANEL_PROTECT_ARGS=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --cwd)
      require_value "$1" "${2-}"
      PANEL_REVIEW_CWD_VALUE="$2"
      shift 2
      ;;
    --cwd=*)
      PANEL_REVIEW_CWD_VALUE="${1#*=}"
      shift
      ;;
    --protect)
      [ "$#" -ge 2 ] || die "--protect requires a directory"
      PANEL_PROTECT_ARGS+=("$2")
      shift 2
      ;;
    --protect=*)
      PANEL_PROTECT_ARGS+=("${1#*=}")
      shift
      ;;
    --repo)
      # Compatibility no-op: path-based discovery is the only mode.
      shift
      ;;
    --)
      shift
      break
      ;;
    --*)
      die "unknown option: $1"
      ;;
    *)
      break
      ;;
  esac
done

PROMPT_FILE="${1:-}"
VENDORS_YAML="${2:-$(panel_default_config)}"
RUN_DIR="${3:-}"
PANEL_CALL_TIMEOUT="${PANEL_CALL_TIMEOUT:-300}"
# At the timeout deadline, keep waiting in windows of this many seconds while
# the vendor is still producing output; kill only after a silent window.
PANEL_CALL_TIMEOUT_EXTEND="${PANEL_CALL_TIMEOUT_EXTEND:-300}"
# Optional cheap-model idle probe (shared/vendors README, "Idle Probe"): when a
# call is silent past its timeout, ask this vendor whether to extend or kill
# instead of killing mechanically. Unset keeps the mechanical watchdog.
PANEL_IDLE_PROBE_ARGS=()
if [ -n "${PANEL_IDLE_PROBE_VENDOR:-}" ]; then
  PANEL_IDLE_PROBE_ARGS+=(--idle-probe-vendor "$PANEL_IDLE_PROBE_VENDOR")
  if [ -n "${PANEL_IDLE_PROBE_MODEL:-}" ]; then
    PANEL_IDLE_PROBE_ARGS+=(--idle-probe-model "$PANEL_IDLE_PROBE_MODEL")
  fi
  if [ -n "${PANEL_IDLE_PROBE_EFFORT:-}" ]; then
    PANEL_IDLE_PROBE_ARGS+=(--idle-probe-effort "$PANEL_IDLE_PROBE_EFFORT")
  fi
fi

if [ -z "$PROMPT_FILE" ] || [ -z "$RUN_DIR" ]; then
  usage >&2
  exit 2
fi
if [ ! -r "$PROMPT_FILE" ]; then
  printf "FAIL: cannot read prompt file at %s\n" "$PROMPT_FILE" >&2
  exit 2
fi
panel_require_config "$VENDORS_YAML"
mkdir -p "$RUN_DIR"
RUN_DIR="$(cd "$RUN_DIR" && pwd -P)"

if [ -z "$PANEL_REVIEW_CWD_VALUE" ]; then
  die "--cwd is required (or set PANEL_REVIEW_CWD); panel reviews are path-based"
fi
if [ ! -d "$PANEL_REVIEW_CWD_VALUE" ]; then
  printf "FAIL: --cwd is not a directory: %s\n" "$PANEL_REVIEW_CWD_VALUE" >&2
  exit 2
fi
PANEL_REVIEW_CWD_VALUE="$(cd "$PANEL_REVIEW_CWD_VALUE" && pwd -P)"
if command -v git >/dev/null 2>&1 \
    && git -C "$PANEL_REVIEW_CWD_VALUE" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  PANEL_REVIEW_GIT_ROOT=$(git -C "$PANEL_REVIEW_CWD_VALUE" rev-parse --show-toplevel)
  PANEL_REVIEW_GIT_ROOT="$(cd "$PANEL_REVIEW_GIT_ROOT" && pwd -P)"
  case "$RUN_DIR/" in
    "$PANEL_REVIEW_GIT_ROOT"/*)
      printf "FAIL: output_dir must be outside reviewed git worktree: %s\n" "$RUN_DIR" >&2
      printf "Use a temp dir such as %s/panel-review.XXXXXX.\n" "$(panel_scratch_root)" >&2
      exit 2
      ;;
  esac
fi

# Reviewers run with --yolo inside the reviewed root, so tell every one of
# them, in the prompt itself, which paths are off-limits for writes. The
# git-state check below stays as the backstop.
PANEL_PROTECTED_PATHS=("${PANEL_REVIEW_GIT_ROOT:-$PANEL_REVIEW_CWD_VALUE}")
if [ -n "${PANEL_PROTECT_PATHS:-}" ]; then
  IFS=':' read -r -a _panel_env_protect <<< "$PANEL_PROTECT_PATHS"
  PANEL_PROTECT_ARGS+=(${_panel_env_protect[@]+"${_panel_env_protect[@]}"})
fi
for _protect in ${PANEL_PROTECT_ARGS[@]+"${PANEL_PROTECT_ARGS[@]}"}; do
  [ -n "$_protect" ] || continue
  if [ -d "$_protect" ]; then
    _protect="$(cd "$_protect" && pwd -P)"
  fi
  PANEL_PROTECTED_PATHS+=("$_protect")
done

REVIEW_PROMPT_FILE="$RUN_DIR/.reviewer-prompt.txt"
{
  printf '%s\n' "This is a read-only review. Do not create, modify, move, or delete anything under these paths, including scratch files, notes, test output, or a saved copy of your answer:"
  printf -- '- %s\n' "${PANEL_PROTECTED_PATHS[@]}"
  printf '%s\n' "If you need scratch space, make a temporary directory outside them (for example with mktemp -d). Print your complete answer to stdout; do not save it to a file and reply with only its path."
  printf '\n'
  cat "$PROMPT_FILE"
} > "$REVIEW_PROMPT_FILE"

repo_state_path() {
  local label="$1"
  local kind="$2"

  printf "%s\n" "$RUN_DIR/.repo-state/$label.$kind"
}

snapshot_repo_state() {
  local label="$1"
  local state_dir="$RUN_DIR/.repo-state"

  if [ -z "$PANEL_REVIEW_GIT_ROOT" ]; then
    return
  fi

  PANEL_REVIEW_GIT_GUARD=1
  mkdir -p "$state_dir"
  git -C "$PANEL_REVIEW_CWD_VALUE" status --porcelain=v1 -z > "$(repo_state_path "$label" status)"
  git -C "$PANEL_REVIEW_CWD_VALUE" diff --no-ext-diff --binary > "$(repo_state_path "$label" diff)"
  git -C "$PANEL_REVIEW_CWD_VALUE" diff --cached --no-ext-diff --binary > "$(repo_state_path "$label" cached.diff)"
  # A reviewer that commits, resets, or switches branches leaves status/diff
  # clean, so also pin the checked-out ref and its commit.
  {
    git -C "$PANEL_REVIEW_CWD_VALUE" symbolic-ref -q HEAD || printf 'detached\n'
    git -C "$PANEL_REVIEW_CWD_VALUE" rev-parse -q --verify HEAD || printf 'unborn\n'
  } > "$(repo_state_path "$label" head)"
}

repo_state_changed() {
  local kind=""

  if [ "$PANEL_REVIEW_GIT_GUARD" != "1" ]; then
    return 1
  fi

  for kind in status diff cached.diff head; do
    if ! cmp -s "$(repo_state_path before "$kind")" "$(repo_state_path after "$kind")"; then
      return 0
    fi
  done
  return 1
}

PANEL_IDS=()
while IFS= read -r id; do
  [ -z "$id" ] || PANEL_IDS+=("$id")
done < <(panel_yaml_panel_ids "$VENDORS_YAML")
if [ "${#PANEL_IDS[@]}" -lt 2 ]; then
  printf "FAIL: need >=2 configured panel calls for divergence signal, have %d.\n" "${#PANEL_IDS[@]}" >&2
  exit 1
fi

launch_one() {
  local id="$1"
  local call_dir="$RUN_DIR/$id"
  local out_file="$call_dir/out"
  local log_file="$call_dir/log"
  local wrapper_log="$call_dir/call.log"
  local status_file="$call_dir/status"
  local vendor=""
  local label=""
  local reason=""
  local vendor_code=""
  local code=0
  local -a call_args=()

  mkdir -p "$call_dir"
  vendor=$(panel_yaml_value "$VENDORS_YAML" panel "$id" vendor)
  while IFS= read -r -d '' arg; do
    call_args+=("$arg")
  done < <(panel_call_args "$VENDORS_YAML" panel "$id")

  if "$PANEL_VENDOR_CALL" \
    "${call_args[@]}" \
    --cwd "$PANEL_REVIEW_CWD_VALUE" \
    --yolo \
    --id "$id" \
    --timeout "$PANEL_CALL_TIMEOUT" \
    --timeout-extend "$PANEL_CALL_TIMEOUT_EXTEND" \
    ${PANEL_IDLE_PROBE_ARGS[@]+"${PANEL_IDLE_PROBE_ARGS[@]}"} \
    --prompt-file "$REVIEW_PROMPT_FILE" \
    --output-dir "$RUN_DIR" \
    --min-success 1 > "$wrapper_log" 2>&1; then
    code=0
  else
    code=$?
  fi
  if [ -r "$status_file" ]; then
    vendor_code=$(awk -F= '$1 == "exit_code" { print $2; exit }' "$status_file")
    label=$(awk -F= '$1 == "label" { print $2; exit }' "$status_file")
    reason=$(awk -F= '$1 == "reason" { print $2; exit }' "$status_file")
  fi
  [ -n "$vendor_code" ] && code="$vendor_code"

  {
    printf "id=%s\n" "$id"
    printf "kind=panel\n"
    printf "vendor=%s\n" "$vendor"
    printf "mode=repo\n"
    printf "cwd=%s\n" "$PANEL_REVIEW_CWD_VALUE"
    printf "yolo=1\n"
    [ -z "$label" ] || printf "label=%s\n" "$label"
    printf "exit_code=%s\n" "$code"
    printf "output=%s\n" "$out_file"
    printf "log=%s\n" "$log_file"
    printf "call_log=%s\n" "$wrapper_log"
    [ -z "$reason" ] || printf "reason=%s\n" "$reason"
  } > "$status_file"

  return "$code"
}

snapshot_repo_state before

PIDS=()
for id in "${PANEL_IDS[@]}"; do
  launch_one "$id" &
  PIDS+=("$!")
done

for pid in "${PIDS[@]}"; do
  wait "$pid" 2>/dev/null || true
done

snapshot_repo_state after
if repo_state_changed; then
  printf "FAIL: repo state changed during path-based panel review.\n" >&2
  printf "Reviewers run with --yolo for read-only inspection only; no changes were reverted.\n" >&2
  printf "Inspect current status and snapshots under %s/.repo-state.\n" "$RUN_DIR" >&2
  git -C "$PANEL_REVIEW_CWD_VALUE" status --short >&2 || true
  exit 1
fi

SUCCESS=0
for id in "${PANEL_IDS[@]}"; do
  code=$(awk -F= '$1 == "exit_code" { print $2; exit }' "$RUN_DIR/$id/status" 2>/dev/null || printf "missing")
  if [ "$code" = "0" ] && [ -s "$RUN_DIR/$id/out" ]; then
    SUCCESS=$((SUCCESS + 1))
  fi
done

if [ "$SUCCESS" -lt 2 ]; then
  printf "FAIL: need >=2 successful panel outputs, have %d.\n" "$SUCCESS" >&2
  printf "Inspect logs in %s.\n" "$RUN_DIR" >&2
  exit 1
fi

printf "OK: %d of %d panel calls completed. Outputs in %s\n" "$SUCCESS" "${#PANEL_IDS[@]}" "$RUN_DIR"
