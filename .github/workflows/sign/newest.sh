#!/usr/bin/env bash
set -uo pipefail
ref=refs/remotes/origin/$STATEMENTS_BRANCH
current() {
  local ours=$1 name entry statement bundle signed_commit seq max_age der run start age
  current_sequence=
  current_commit=
  name=$(basename "$ours" .statement.json)
  entry=$(git show "$ref:$name/index.json" | jq -ce '.[0] | select(type == "object")') || return 1
  statement=$(jq -r .statement <<<"$entry") && bundle=$(jq -r .bundle <<<"$entry") || return 1
  [[ $statement =~ ^$name/[1-9][0-9]{0,8}-[0-9]{8}T[0-9]{6}Z\.statement\.json$ ]] && [ "$bundle" = "${statement%.statement.json}.sigstore.json" ] || return 1
  git show "$ref:$statement" >"$RUNNER_TEMP/newest.statement.json" || return 1
  git show "$ref:$bundle" >"$RUNNER_TEMP/newest.sigstore.json" || return 1
  jq -e --slurpfile ours "$ours" 'del(.time, .sequence, .pins_commit) == ($ours[0] | del(.time, .sequence, .pins_commit))' "$RUNNER_TEMP/newest.statement.json" >/dev/null || return 1
  seq=$(jq -er '.sequence | select(type == "number")' "$RUNNER_TEMP/newest.statement.json") && [[ $seq =~ ^[1-9][0-9]{0,8}$ ]] || return 1
  [ "$(jq -r '.sequence // ""' <<<"$entry")" = "$seq" ] && [[ $statement == "$name/$seq-"* ]] || return 1
  signed_commit=$(jq -r .pins_commit "$RUNNER_TEMP/newest.statement.json") && [[ $signed_commit =~ ^[0-9a-f]{40}$ ]] || return 1
  case $name in
    pods-*|desktop) max_age=$FRESH_PODS && [ "$signed_commit" = "$COMMIT" ] || return 1 ;;
    *) max_age=$FRESH ;;
  esac
  "$RUNNER_TEMP/cosign" verify-blob --bundle "$RUNNER_TEMP/newest.sigstore.json" --use-signed-timestamps --certificate-identity "$IDENTITY" --certificate-oidc-issuer "$ISSUER" \
    --certificate-github-workflow-sha "$signed_commit" "$RUNNER_TEMP/newest.statement.json" >/dev/null 2>&1 || return 1
  der=$(jq -er '.verificationMaterial | if (.tlogEntries | length) == 1 then .certificate.rawBytes else error("not one log entry") end' "$RUNNER_TEMP/newest.sigstore.json") || return 1
  run=$(base64 -d <<<"$der" | openssl x509 -inform DER -noout -text | grep -A1 -F '1.3.6.1.4.1.57264.1.21:' | tail -n 1) && [[ $run =~ /actions/runs/[0-9]+/attempts/1$ ]] || return 1
  start=$(base64 -d <<<"$der" | openssl x509 -inform DER -noout -startdate) && start=$(date -u -d "${start#notBefore=}" +%s) || return 1
  age=$(($(date -u +%s) - start))
  [ "$age" -ge 0 ] && [ "$age" -lt "$max_age" ] || return 1
  current_sequence=$seq
  current_commit=$signed_commit
}
if git ls-remote --exit-code origin "refs/heads/$STATEMENTS_BRANCH" >/dev/null && git fetch -q --no-tags origin "+refs/heads/$STATEMENTS_BRANCH:$ref"; then
  # why: shipped morse-core clients require prod and vendor-v5 at the same sequence and pins_commit.
  coupled=(prod vendor-v5 vendor)
  coupled_key=
  coupled_ok=1
  for name in "${coupled[@]}"; do
    ours=$RUNNER_TEMP/signed/$name.statement.json
    if [ -f "$ours" ] && current "$ours"; then
      key="$current_sequence:$current_commit"
      if [ -z "$coupled_key" ]; then
        coupled_key=$key
      elif [ "$key" != "$coupled_key" ]; then
        coupled_ok=0
        break
      fi
    else
      coupled_ok=0
      break
    fi
  done
  if [ "$coupled_ok" = 1 ]; then
    for name in "${coupled[@]}"; do
      echo "the newest $name statement on $STATEMENTS_BRANCH already signs this, recently enough, so this run does not sign it"
      rm -- "$RUNNER_TEMP/signed/$name.statement.json"
    done
  fi
  for ours in "$RUNNER_TEMP"/signed/*.statement.json; do
    [ -e "$ours" ] || continue
    name=$(basename "$ours" .statement.json)
    case $name in
      prod|vendor-v5|vendor) continue ;;
    esac
    if current "$ours"; then
      echo "the newest $name statement on $STATEMENTS_BRANCH already signs this, recently enough, so this run does not sign it"
      rm -- "$ours"
    fi
  done
fi
if ! compgen -G "$RUNNER_TEMP/signed/*.statement.json" >/dev/null; then
  echo "the newest statements on $STATEMENTS_BRANCH already sign all of these, recently enough, so this run commits nothing"
  echo "current=true" >>"$GITHUB_OUTPUT"
fi
