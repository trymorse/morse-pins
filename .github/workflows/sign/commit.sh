#!/usr/bin/env bash
set -euo pipefail
export GIT_INDEX_FILE=$RUNNER_TEMP/statements.index
branch=refs/heads/$STATEMENTS_BRANCH
ref=refs/remotes/origin/$STATEMENTS_BRANCH
stamp=${TIME//[-:]/}
[[ $SEQUENCE =~ ^[1-9][0-9]{0,8}$ ]] && [[ $stamp =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || { echo "::error::bad sequence $SEQUENCE or time $TIME" >&2; exit 1; }

# why: sign and keep-alive use separate concurrency groups, so retry once or twice if the other pushed first.
for push_try in 1 2 3; do
  rm -f "$GIT_INDEX_FILE"
  found=0
  git ls-remote --exit-code origin "$branch" >/dev/null || found=$?
  parents=()
  case $found in
    0)
      git fetch -q --no-tags origin "+$branch:$ref"
      parents=(-p "$(git rev-parse "$ref^{commit}")")
      git read-tree "$ref"
      ;;
    2) git read-tree --empty ;;
    *) echo "::error::$branch of origin could not be read, so nothing is committed." >&2; exit 1 ;;
  esac
  names=()
  for statement in "$RUNNER_TEMP"/signed/*.statement.json; do
    name=$(basename "$statement" .statement.json)
    [[ $name =~ ^(dev|prod|vendor|vendor-v5|vendor-v6|vendor-v7|morse-hosts|routes-dev|routes-prod|pods-dev|pods-prod|desktop)$ ]] || { echo "::error::unknown statement $name" >&2; exit 1; }
    names+=("$name")
    for suffix in statement.json sigstore.json; do
      path=$name/$SEQUENCE-$stamp.$suffix
      [ -z "$(git ls-files -- "$path")" ] || { echo "::error::$STATEMENTS_BRANCH already holds $path, so nothing is committed." >&2; exit 1; }
      git update-index --add --cacheinfo "100644,$(git hash-object -w -- "${statement%.statement.json}.$suffix"),$path"
    done
    git ls-files -- "$name/" | jq -Rn --arg name "$name" '
      [inputs | capture("^\($name)/(?<sequence>[1-9][0-9]{0,8})-(?<stamp>[0-9]{8}T[0-9]{6}Z)\\.statement\\.json$")
        | {sequence: (.sequence | tonumber),
           time: (.stamp | "\(.[0:4])-\(.[4:6])-\(.[6:8])T\(.[9:11]):\(.[11:13]):\(.[13:15])Z"),
           statement: "\($name)/\(.sequence)-\(.stamp).statement.json",
           bundle: "\($name)/\(.sequence)-\(.stamp).sigstore.json"}]
      | group_by(.sequence) | map(max_by(.time)) | sort_by(.sequence) | reverse | .[:10]' >"$RUNNER_TEMP/index.json"
    for bundle in $(jq -r '.[].bundle' "$RUNNER_TEMP/index.json"); do
      [ -n "$(git ls-files -- "$bundle")" ] || { echo "::error::$STATEMENTS_BRANCH holds no $bundle, so nothing is committed." >&2; exit 1; }
    done
    git update-index --add --cacheinfo "100644,$(git hash-object -w -- "$RUNNER_TEMP/index.json"),$name/index.json"
    if [ "$name" = desktop ]; then
      # why: desktop/latest.json is the one statement the updater reads, so it is the one the index
      # ranks first, never this run's when a late run of an older commit signs below a newer one.
      git show ":$(jq -r '.[0].statement' "$RUNNER_TEMP/index.json")" >"$RUNNER_TEMP/latest.statement.json"
      git show ":$(jq -r '.[0].bundle' "$RUNNER_TEMP/index.json")" >"$RUNNER_TEMP/latest.sigstore.json"
      jq -cn --rawfile statement "$RUNNER_TEMP/latest.statement.json" --rawfile bundle "$RUNNER_TEMP/latest.sigstore.json" \
        '{statement: $statement, bundle: $bundle}' >"$RUNNER_TEMP/desktop-latest.json"
      git update-index --add --cacheinfo "100644,$(git hash-object -w -- "$RUNNER_TEMP/desktop-latest.json"),desktop/latest.json"
    fi
  done
  commit_sha=$(git commit-tree "$(git write-tree)" "${parents[@]}" \
    -m "Sign ${names[*]} at sequence $SEQUENCE" \
    -m "Signed at $COMMIT by the first attempt of $GITHUB_EVENT_NAME run $GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID.")
  if git -c http.extraHeader="AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)" push -q origin "$commit_sha:$branch"; then
    echo "committed ${names[*]} at sequence $SEQUENCE to $STATEMENTS_BRANCH as $commit_sha"
    exit 0
  fi
  if [ "$push_try" -eq 3 ]; then
    echo "::error::pushing $commit_sha to $STATEMENTS_BRANCH failed after 3 attempts" >&2
    exit 1
  fi
done
