#!/usr/bin/env bash
set -euo pipefail
cosign=$RUNNER_TEMP/cosign
checker=$RUNNER_TEMP/cosignatures
tuf=$RUNNER_TEMP/tuf.json
[ -x "$checker" ] || chmod +x "$checker"
"$checker" tuf "$TUF_URL" >"$tuf" || { echo "::error::Sigstore's TUF set could not be read from $TUF_URL, so nothing is signed." >&2; exit 1; }

sign_one() {
  local statement=$1
  local name bundle try status
  name=$(basename "$statement" .statement.json)
  bundle=${statement%.statement.json}.sigstore.json
  # why: each parallel cosign process uses its own TUF_ROOT so concurrent runs never race on ~/.sigstore.
  export TUF_ROOT="$RUNNER_TEMP/tuf-root-$name"
  mkdir -p "$TUF_ROOT"
  for try in $(seq "$TRIES"); do
    rm -f -- "$bundle"
    if "$cosign" sign-blob --yes --signing-config "$SIGNING_CONFIG" --bundle "$bundle" "$statement" &&
      "$cosign" verify-blob --bundle "$bundle" --use-signed-timestamps --certificate-identity "$IDENTITY" --certificate-oidc-issuer "$ISSUER" \
        --certificate-github-workflow-sha "$COMMIT" "$statement"; then
      status=0
      "$checker" count "$tuf" "$bundle" || status=$?
      if [ "$status" -eq 0 ]; then
        return 0
      fi
      if [ "$status" -eq 2 ]; then
        echo "::warning::signature $try of $TRIES of $(basename "$statement") has too few cosignatures, so it is signed again."
        continue
      fi
    fi
    break
  done
  if [ "$(basename "$statement")" = desktop.statement.json ]; then
    echo "::warning::No witnessed desktop catalog is ready; keeping the last signed catalog."
    rm -f -- "$statement" "$bundle"
    return 0
  fi
  echo "::error::No witnessed bundle for $(basename "$statement"), so nothing is committed. The next scheduled run signs again." >&2
  return 1
}

max_jobs=${SIGN_CONCURRENCY:-4}
[[ $max_jobs =~ ^[1-9][0-9]*$ ]] || { echo "::error::bad SIGN_CONCURRENCY: $max_jobs" >&2; exit 1; }

running=0
failed=0
logs=()
for statement in "$RUNNER_TEMP"/signed/*.statement.json; do
  [ -e "$statement" ] || continue
  if [ "$running" -ge "$max_jobs" ]; then
    wait -n || failed=1
    running=$((running - 1))
    if [ "$max_jobs" -eq 1 ] && [ "$failed" -ne 0 ]; then
      break
    fi
  fi
  log=$RUNNER_TEMP/sign-$(basename "$statement" .statement.json).log
  logs+=("$log")
  sign_one "$statement" >"$log" 2>&1 &
  running=$((running + 1))
done
while [ "$running" -gt 0 ]; do
  wait -n || failed=1
  running=$((running - 1))
done
for log in "${logs[@]}"; do
  [ -f "$log" ] && cat "$log"
done
[ "$failed" -eq 0 ] || exit 1
if ! compgen -G "$RUNNER_TEMP/signed/*.statement.json" >/dev/null; then
  echo 'empty=true' >>"$GITHUB_OUTPUT"
fi
