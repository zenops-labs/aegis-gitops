#!/usr/bin/env bash
#
# Capture the showcase screenshots for lab-aegis, then open the two AWS Console
# pages for manual browser captures. Run it before teardown, never after.
#
#   AEGIS_API_DIR=/path/to/aegis-api ./scripts/capture-showcase.sh
#
# What it produces, in docs/screenshots/:
#   01-eks-graviton-argocd.png    nodes, Argo CD applications, pods
#   02-live-alb-smoke-test.png    the 8-step smoke test against the live ALB
#   03-ebpf-network-policy.png    the packet test and PolicyEndpoints
#   0N-*.log                      the same output as plain text, always written
#
# Each terminal section runs in its own Terminal.app window, and the script captures
# that window's rectangle with screencapture. The browser pages (04, 05) are opened
# for you to capture by hand, because a browser window has no stable CLI handle.
#
# ## Why there are two outputs
#
# screencapture needs Screen Recording permission for the terminal app that runs it.
# Without that permission macOS writes an image without the window's contents, and
# the exit status is still 0. The script therefore checks the size of each PNG and
# warns when it is suspiciously small. The text logs are written in every case, so
# the evidence survives a missing permission.
#
# ## Secrets
#
# The JWT is minted inside each runner's own shell, from the key in ~/.aegis, and
# is never echoed or written to disk. The runner scripts live in a temporary
# directory outside the repository and are removed on exit. They contain paths and
# the command text, not secrets.
#
# Requires: macOS (osascript, screencapture, open), kubectl with a valid session for
# lab-aegis, cargo, and an aegis-api checkout named by AEGIS_API_DIR.

set -euo pipefail

if [ "$(uname -s)" != "Darwin" ]; then
  printf 'this script drives macOS Terminal and screencapture; run it on macOS\n' >&2
  exit 2
fi

readonly REPO="$(cd "$(dirname "$0")/.." && pwd)"
readonly OUT="${REPO}/docs/screenshots"
readonly API_DIR="${AEGIS_API_DIR:?set AEGIS_API_DIR to the aegis-api checkout}"
readonly KEY="${AEGIS_JWT_KEY:-$HOME/.aegis/dev-jwt-private.pem}"
export AWS_PROFILE="${AWS_PROFILE:-aegis}"
export AWS_REGION="${AWS_REGION:-ap-southeast-2}"

# Window geometry in screen points. Wide enough for the policy output without
# wrapping, tall enough for the nodes and pods tables.
readonly WIN_LEFT=80 WIN_TOP=60 WIN_RIGHT=1320 WIN_BOTTOM=980

# A PNG smaller than this is almost certainly the wallpaper, not the window.
readonly MIN_PNG_BYTES=30000

readonly WORK="$(mktemp -d "${TMPDIR:-/tmp}/aegis-showcase.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$OUT"

log() { printf '==> %s\n' "$*"; }

# make_runner NAME TITLE BODY_FILE
#   Writes a runner script that prints a header, runs the body with all output tee'd
#   to the log, marks itself done, then waits for the capture to finish.
make_runner() {
  local name="$1" title="$2" body="$3"
  local runner="${WORK}/${name}.sh"
  local log_file="${OUT}/${name}.log"
  local done_mark="${WORK}/${name}.done"
  local close_mark="${WORK}/${name}.close"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'export AWS_PROFILE=%q AWS_REGION=%q\n' "$AWS_PROFILE" "$AWS_REGION"
    printf 'REPO=%q API_DIR=%q KEY=%q\n' "$REPO" "$API_DIR" "$KEY"
    printf 'exec > >(tee %q) 2>&1\n' "$log_file"
    printf 'cd "$REPO"\n'
    printf 'printf "\\n== %%s\\n\\n" %q\n' "$title"
    cat "$body"
    printf '\necho\necho "[section complete]"\n'
    printf 'touch %q\n' "$done_mark"
    printf 'for _ in $(seq 1 900); do [ -e %q ] && break; sleep 1; done\n' "$close_mark"
  } > "$runner"
  chmod +x "$runner"
  printf '%s' "$runner"
}

# run_in_terminal RUNNER -> prints the Terminal window id
run_in_terminal() {
  local runner="$1"
  osascript \
    -e 'tell application "Terminal"' \
    -e 'activate' \
    -e "set w to do script \"bash '${runner}'\"" \
    -e 'set bounds of front window to {'"${WIN_LEFT}, ${WIN_TOP}, ${WIN_RIGHT}, ${WIN_BOTTOM}"'}' \
    -e 'return id of front window' \
    -e 'end tell'
}

# capture_window WINDOW_ID OUT_PNG
capture_window() {
  local id="$1" png="$2" l t r b
  local bounds
  bounds="$(osascript -e 'tell application "Terminal"' \
    -e "get bounds of window id ${id}" -e 'end tell' | tr -d ' ')"
  IFS=, read -r l t r b <<< "$bounds"
  screencapture -x -R"${l},${t},$((r - l)),$((b - t))" "$png"
  local bytes
  bytes="$(wc -c < "$png" | tr -d ' ')"
  if [ "$bytes" -lt "$MIN_PNG_BYTES" ]; then
    printf '    WARNING: %s is %s bytes. Grant Screen Recording to Terminal in\n' "$png" "$bytes" >&2
    printf '    System Settings > Privacy & Security > Screen & System Audio Recording,\n' >&2
    printf '    then re-run. The text log next to it is complete either way.\n' >&2
  fi
}

# wait_for_done NAME: blocks until the runner touches its done marker
wait_for_done() {
  local mark="${WORK}/$1.done" i=0
  while [ ! -e "$mark" ]; do
    i=$((i + 1))
    if [ "$i" -gt 900 ]; then
      printf '    timed out waiting for section %s\n' "$1" >&2
      return 1
    fi
    sleep 1
  done
}

# can_capture: true only if this process may read the screen. Without Screen
# Recording permission screencapture fails for every rectangle, so one probe at
# startup decides the mode for the whole run.
can_capture() {
  screencapture -x -R0,0,1,1 "${WORK}/probe.png" >/dev/null 2>&1 && [ -s "${WORK}/probe.png" ]
}

# run_inline NAME TITLE BODY_FILE: runs the section in this shell, text log only
run_inline() {
  local name="$1" title="$2" body="$3"
  local log_file="${OUT}/${name}.log"
  (
    export AWS_PROFILE AWS_REGION API_DIR KEY
    cd "$REPO"
    printf '\n== %s\n\n' "$title"
    bash "$body"
    printf '\n[section complete]\n'
  ) 2>&1 | tee >(sed -E $'s/\x1b\\[[0-9;]*m//g' > "$log_file")
}

# capture_section NAME TITLE BODY_FILE PNG_NAME
capture_section() {
  local name="$1" title="$2" body="$3" png="$4"
  local runner win_id
  if [ "$CAPTURE" != "1" ]; then
    log "text log only for ${name} (no screen capture permission)"
    run_inline "$name" "$title" "$body"
    printf '    wrote %s\n' "${OUT}/${name}.log"
    return 0
  fi
  runner="$(make_runner "$name" "$title" "$body")"
  log "capturing ${png}"
  win_id="$(run_in_terminal "$runner")"
  wait_for_done "$name"
  sleep 2   # let the last line render before the rectangle is taken
  capture_window "$win_id" "${OUT}/${png}"
  touch "${WORK}/${name}.close"   # lets the runner exit, so the window closes
  printf '    saved %s\n' "${OUT}/${png}"
}

# ----------------------------------------------------------------- section bodies

cat > "${WORK}/body-01" <<'BODY'
kubectl get nodes -L kubernetes.io/arch,node.kubernetes.io/instance-type
echo
kubectl -n argocd get applications
echo
kubectl -n argocd get applications --no-headers \
  | awk '$2=="Synced" && $3=="Healthy" {n++} END {printf "%d of %d applications Synced and Healthy\n", n+0, NR}'
echo
echo "--- aegis-dev"
kubectl -n aegis-dev get pods
echo
echo "--- aegis-data"
kubectl -n aegis-data get pods
BODY

cat > "${WORK}/body-02" <<'BODY'
# The token exists only in this shell's memory. Its length is printed, not its value.
TOKEN="$(cd "$API_DIR" && JWT_ALGORITHM=RS256 JWT_ISSUER=aegis-local JWT_AUDIENCE=aegis-api \
  JWT_KEY="$(cat "$KEY")" cargo run --quiet --bin aegis-token-fixture -- --subject demo --ttl 900 2>/dev/null)"
echo "token minted in memory (${#TOKEN} characters, value not shown)"
echo
AEGIS_TOKEN="$TOKEN" ./scripts/smoke-test.sh aegis-dev
echo "smoke-test exit status: $?"
BODY

cat > "${WORK}/body-03" <<'BODY'
./tools/verify-network-policy.sh
echo "verify-network-policy exit status: $?"
echo
kubectl get policyendpoints -A | head -40
BODY

# ------------------------------------------------------------------------ run

log "pre-flight: cluster session"
if ! kubectl -n argocd get applications >/dev/null 2>&1; then
  printf 'kubectl cannot reach lab-aegis. Run: aws login --profile %s\n' "$AWS_PROFILE" >&2
  exit 1
fi

CAPTURE=0
if can_capture; then
  CAPTURE=1
  log "screen capture is available: PNGs will be written"
else
  log "screen capture is NOT available to this process."
  printf '    Grant Screen Recording to the app running this script, in\n' >&2
  printf '    System Settings > Privacy & Security > Screen & System Audio Recording,\n' >&2
  printf '    restart that app, and re-run. Text logs are written meanwhile.\n' >&2
fi

capture_section "01-eks-graviton-argocd" \
  "EKS on Graviton, and Argo CD reconciling four applications" \
  "${WORK}/body-01" "01-eks-graviton-argocd.png"

capture_section "02-live-alb-smoke-test" \
  "Live ALB, end to end: authenticated 8-step smoke test" \
  "${WORK}/body-02" "02-live-alb-smoke-test.png"

capture_section "03-ebpf-network-policy" \
  "Kernel-level NetworkPolicy enforcement: cross-namespace RST, data plane open" \
  "${WORK}/body-03" "03-ebpf-network-policy.png"

log "opening the two AWS Console pages for manual browser captures"
open "https://ap-southeast-2.console.aws.amazon.com/eks/home?region=ap-southeast-2#/clusters/lab-aegis"
sleep 3
open "https://ap-southeast-2.console.aws.amazon.com/ec2/home?region=ap-southeast-2#LoadBalancers:"

if [ "$CAPTURE" = "1" ]; then
  printf '\nTerminal captures are in %s:\n' "$OUT"
  printf '  01-eks-graviton-argocd.png\n  02-live-alb-smoke-test.png\n  03-ebpf-network-policy.png\n'
  printf 'The .log files next to them hold the same output as text.\n'
else
  printf '\nNo PNGs were written: screen capture was unavailable. The text logs are in %s:\n' "$OUT"
  printf '  01-eks-graviton-argocd.log\n  02-live-alb-smoke-test.log\n  03-ebpf-network-policy.log\n'
  printf 'Grant Screen Recording, restart the app, and re-run for the PNGs.\n'
fi

cat <<EOF

Browser captures still to take (save them into ${OUT}):
  04-aws-eks-cluster.png      the lab-aegis cluster page
  05-aws-alb-healthy.png      the Load Balancers page, with the k8s-aegisdev ALB

Teardown has NOT been run. When you are finished with the screenshots:
  AWS_PROFILE=${AWS_PROFILE} AWS_REGION=${AWS_REGION} ./scripts/teardown-eks.sh --yes
EOF
