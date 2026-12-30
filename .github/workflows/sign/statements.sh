#!/usr/bin/env bash
set -euo pipefail
[[ $SEQUENCE =~ ^[1-9][0-9]{0,8}$ ]] || { echo "bad sequence: $SEQUENCE" >&2; exit 1; }
[[ $COMMIT =~ ^[0-9a-f]{40}$ ]] || { echo "bad commit: $COMMIT" >&2; exit 1; }
[[ $TIME =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || { echo "bad time: $TIME" >&2; exit 1; }
read -ra files <<<"$VENDOR_FILES"
read -ra v5_files <<<"$VENDOR_V5_FILES"
read -ra v6_files <<<"$VENDOR_V6_FILES"
read -ra v7_files <<<"$VENDOR_V7_FILES"
for file in enclave_pins.json "${files[@]}" "${v5_files[@]}" "${v6_files[@]}" "${v7_files[@]}"; do
  [ -f "$file" ] && [ ! -L "$file" ] || { echo "$file is not a regular file" >&2; exit 1; }
  [ "$(git ls-tree --format='%(objectmode) %(objectname)' "$COMMIT" -- "$file")" = "100644 $(git hash-object -- "$file")" ] ||
    { echo "$file is not the regular file at $COMMIT" >&2; exit 1; }
done
git log --first-parent --reverse --format=%H "$COMMIT" -- enclave_pins.json | while read -r sha; do
  printf '{"commit":"%s","pins":' "$sha"
  git show "$sha:enclave_pins.json"
  printf '}\n'
done | jq -n '
  def image: "\(.environment) \(.pcr0) \(.pcr1) \(.pcr2)";
  reduce inputs as $version ({revoked: {}};
    if .refused then .
    elif ($version.pins | type) != "array" then .refused = "enclave_pins.json at \($version.commit) is not a list"
    else .revoked as $revoked
      | ([$version.pins[] | select(.revoked == false and $revoked[image])] | first) as $again
      | if $again then .refused = "enclave_pins.json at \($version.commit) lists the \($again.environment) image with pcr0 \($again.pcr0) unrevoked, and an earlier version revoked it"
        else .revoked += ([$version.pins[] | select(.revoked == true) | {key: image, value: true}] | from_entries) end
    end)
  | if .refused then error(.refused) else empty end'
mkdir "$RUNNER_TEMP/signed"
for environment in $(jq -r 'map(.environment) | unique[]' enclave_pins.json); do
  [[ $environment =~ ^(dev|prod)$ ]] || { echo "unknown environment: $environment" >&2; exit 1; }
  jq -jcS --arg environment "$environment" --argjson sequence "$SEQUENCE" --arg commit "$COMMIT" --arg time "$TIME" '
    [.[] | select(.environment == $environment) | {pcr0, pcr1, pcr2, revoked}] | sort_by(.pcr0)
    | if length == 0 then error("no \($environment) images")
      elif any(.[]; [.pcr0, .pcr1, .pcr2] | any(type != "string" or ((length == 96 and test("^[0-9a-f]{96}$")) | not)))
      then error("a PCR is not 96 lowercase hex digits")
      elif any(.[]; .revoked | type != "boolean") then error("revoked is not a boolean")
      elif (map(.pcr0) | unique | length) != length then error("a pcr0 is listed twice")
      else . end
    | {type: "morse-enclave-pins-v1", environment: $environment, sequence: $sequence,
       pins_commit: $commit, time: $time, images: .}' enclave_pins.json >"$RUNNER_TEMP/signed/$environment.statement.json"
done
jcs() {
  local allow_newline=0
  if [ "${1:-}" = --allow-newline ]; then
    allow_newline=1
    shift
  fi
  python3 -I -c '
import json, re, sys
path = sys.argv[1]
disallowed = "[\x00-\x09\x0b-\x1f\x7f]" if sys.argv[2] == "1" else "[\x00-\x1f\x7f]"
def refuse(why):
    sys.exit(f"{path} {why}")
def number(token):
    refuse(f"holds the number {token}, which is not a plain integer below 2^53")
def integer(token):
    if not re.fullmatch("0|-?[1-9][0-9]{0,15}", token) or abs(int(token)) >= 2**53:
        number(token)
    return int(token)
def members(pairs):
    keys = [key for key, _ in pairs]
    for key in keys:
        if keys.count(key) > 1:
            refuse(f"lists the key {key!r} twice")
        if not re.fullmatch("[\x20-\x7e]*", key):
            refuse(f"holds the key {key!r}, which is not printable ASCII")
    return dict(pairs)
def check(value, depth):
    if isinstance(value, (dict, list)):
        if depth > 128:
            refuse("nests deeper than 128")
        for child in value.values() if isinstance(value, dict) else value:
            check(child, depth + 1)
    elif isinstance(value, str):
        if re.search(disallowed, value):
            refuse("holds a string with a control character")
        if re.search("[\ud800-\udfff]", value):
            refuse("holds a string with a lone surrogate")
try:
    text = open(path, "rb").read().decode("utf-8")
except UnicodeDecodeError as e:
    refuse(f"is not UTF-8: {e}")
try:
    document = json.loads(text, parse_int=integer, parse_float=number, parse_constant=number, object_pairs_hook=members)
except json.JSONDecodeError as e:
    refuse(f"is not one JSON document: {e}")
except RecursionError:
    refuse("nests deeper than 128")
if not isinstance(document, dict):
    refuse("is not a JSON object")
check(document, 1)
' "$1" "$allow_newline"
  jq -jcS . "$1" >"$RUNNER_TEMP/jcs"
}
: >"$RUNNER_TEMP/hashes"
for file in $(printf '%s\n' "${files[@]}" "${v5_files[@]}" "${v6_files[@]}" "${v7_files[@]}" | sort -u); do
  jcs "$file"
  hash=$(sha256sum "$RUNNER_TEMP/jcs" | cut -c1-64)
  printf '%s\t%s\n' "$file" "$hash" >>"$RUNNER_TEMP/hashes"
done
for name in vendor vendor-v5 vendor-v6 vendor-v7; do
  case $name in
    vendor) type=morse-vendor-pins-v1 list=${files[*]} ;;
    vendor-v5) type=morse-vendor-pins-v5 list=${v5_files[*]} ;;
    vendor-v6) type=morse-vendor-pins-v6 list=${v6_files[*]} ;;
    vendor-v7) type=morse-vendor-pins-v7 list=${v7_files[*]} ;;
  esac
  jq -jcSRn --arg type "$type" --arg list "$list" --argjson sequence "$SEQUENCE" --arg commit "$COMMIT" --arg time "$TIME" '
    ([inputs | split("\t") | {key: .[0], value: .[1]}] | from_entries) as $hashes
    | {type: $type, sequence: $sequence, pins_commit: $commit, time: $time,
       files: ($list | split(" ") | map({key: (if startswith("v5/") or startswith("v6/") or startswith("v7/") then . else "v4/\(.)" end), value: $hashes[.]}) | from_entries)}' "$RUNNER_TEMP/hashes" >"$RUNNER_TEMP/signed/$name.statement.json"
done
routes_max=4194304
[ ! -L routes ] || { echo "routes is a symlink" >&2; exit 1; }
while IFS= read -r path; do
  [[ $path =~ ^routes/(dev|prod)/(routes\.json|base)$ ]] || { echo "$path is not a file routes/ may hold" >&2; exit 1; }
done < <(git ls-tree -r --name-only "$COMMIT" -- routes/; [ ! -d routes ] || find routes -mindepth 1 ! -type d)
for environment in dev prod; do
  dir=routes/$environment
  [ -e "$dir" ] || [ -L "$dir" ] || [ -n "$(git ls-tree --name-only "$COMMIT" -- "$dir")" ] || continue
  for file in "$dir/routes.json" "$dir/base"; do
    [ -f "$file" ] && [ ! -L "$file" ] || { echo "$file is not a regular file" >&2; exit 1; }
    [ "$(git ls-tree --format='%(objectmode) %(objectname)' "$COMMIT" -- "$file")" = "100644 $(git hash-object -- "$file")" ] ||
      { echo "$file is not the regular file at $COMMIT" >&2; exit 1; }
  done
  [ "$(wc -c <"$dir/base")" = 65 ] && base=$(cat "$dir/base") && [[ $base =~ ^[0-9a-f]{64}$ ]] ||
    { echo "$dir/base is not 64 lowercase hex digits and a newline" >&2; exit 1; }
  size=$(wc -c <"$dir/routes.json")
  [ "$size" -ge 1 ] && [ "$size" -le "$routes_max" ] || { echo "$dir/routes.json is $size bytes, not 1 to $routes_max" >&2; exit 1; }
  hash=$(sha256sum "$dir/routes.json" | cut -c1-64)
  jq -jcSn --arg environment "$environment" --arg base "$base" --arg hash "$hash" --argjson sequence "$SEQUENCE" --arg commit "$COMMIT" --arg time "$TIME" '
    {type: "morse-routes-v1", environment: $environment, base: $base, sequence: $sequence, pins_commit: $commit, time: $time,
     files: {"routes/\($environment)/routes.json": $hash}}' >"$RUNNER_TEMP/signed/routes-$environment.statement.json"
done
pods_max=262144
[ ! -L pods ] || { echo "pods is a symlink" >&2; exit 1; }
while IFS= read -r path; do
  [[ $path =~ ^pods/(dev|prod)/pods\.json$ ]] || { echo "$path is not a file pods/ may hold" >&2; exit 1; }
done < <(git ls-tree -r --name-only "$COMMIT" -- pods/; [ ! -d pods ] || find pods -mindepth 1 ! -type d)
for environment in dev prod; do
  dir=pods/$environment
  [ -e "$dir" ] || [ -L "$dir" ] || [ -n "$(git ls-tree --name-only "$COMMIT" -- "$dir")" ] || continue
  file=$dir/pods.json
  [ -f "$file" ] && [ ! -L "$file" ] || { echo "$file is not a regular file" >&2; exit 1; }
  [ "$(git ls-tree --format='%(objectmode) %(objectname)' "$COMMIT" -- "$file")" = "100644 $(git hash-object -- "$file")" ] ||
    { echo "$file is not the regular file at $COMMIT" >&2; exit 1; }
  size=$(wc -c <"$file")
  [ "$size" -le "$pods_max" ] || { echo "$file is $size bytes, more than $pods_max" >&2; exit 1; }
  jcs "$file"
  hash=$(sha256sum "$RUNNER_TEMP/jcs" | cut -c1-64)
  jq -jcSn --arg environment "$environment" --arg hash "$hash" --argjson sequence "$SEQUENCE" --arg commit "$COMMIT" --arg time "$TIME" '
    {type: "morse-pods-v1", environment: $environment, sequence: $sequence, pins_commit: $commit, time: $time,
     files: {"pods/\($environment)/pods.json": $hash}}' >"$RUNNER_TEMP/signed/pods-$environment.statement.json"
done
morse_hosts_file=morse_hosts_pins.json
morse_hosts_max=262144
if [ -e "$morse_hosts_file" ] || [ -L "$morse_hosts_file" ] || [ -n "$(git ls-tree --name-only "$COMMIT" -- "$morse_hosts_file")" ]; then
  [ -f "$morse_hosts_file" ] && [ ! -L "$morse_hosts_file" ] || { echo "$morse_hosts_file is not a regular file" >&2; exit 1; }
  [ "$(git ls-tree --format='%(objectmode) %(objectname)' "$COMMIT" -- "$morse_hosts_file")" = "100644 $(git hash-object -- "$morse_hosts_file")" ] ||
    { echo "$morse_hosts_file is not the regular file at $COMMIT" >&2; exit 1; }
  size=$(wc -c <"$morse_hosts_file")
  [ "$size" -ge 1 ] && [ "$size" -le "$morse_hosts_max" ] || { echo "$morse_hosts_file is $size bytes, not 1 to $morse_hosts_max" >&2; exit 1; }
  jcs --allow-newline "$morse_hosts_file"
  jq -e '
    def registers: all(.[]; type == "string" and length == 96 and test("^[0-9a-f]{96}$"));
    def tagged:
      (.platform == "tdx" and (keys == ["mrtd", "name", "platform", "rtmr1", "rtmr2"]) and ([.mrtd, .rtmr1, .rtmr2] | registers))
      or (.platform == "snp" and (keys == ["measurement", "name", "platform", "report_data"]) and ([.measurement] | registers)
        and (.report_data == "caller" or .report_data == "snp-kmr-v1"));
    .schema_version as $schema
    | ($schema == 1 or (($schema == 2 or $schema == 3)
      and (.launch_files | type == "array" and length > 0 and all(.[]; ([.name, .content] | all(.[]; type == "string" and length > 0))))))
    and (.min_gpus | type == "number" and . >= 1)
    and (.images | type == "array" and length > 0 and all(.[]; (.name | type == "string" and length > 0)
      and (if $schema == 3 then tagged else ([.mrtd, .rtmr1, .rtmr2] | registers) end)))
    and (.boot_digests | type == "array" and length > 0 and all(.[]; type == "string" and length == 64 and test("^[0-9a-f]{64}$")))
    and (.model_digests | type == "array" and length > 0 and all(.[]; type == "string" and length == 64 and test("^[0-9a-f]{64}$")))
  ' "$RUNNER_TEMP/jcs" >/dev/null || { echo "$morse_hosts_file failed morse-hosts-pins-v1 schema check" >&2; exit 1; }
  hash=$(sha256sum "$RUNNER_TEMP/jcs" | cut -c1-64)
  jq -jcSn --arg hash "$hash" --argjson sequence "$SEQUENCE" --arg commit "$COMMIT" --arg time "$TIME" '
    {type: "morse-hosts-pins-v1", sequence: $sequence, pins_commit: $commit, time: $time,
     files: {"morse_hosts_pins.json": $hash}}' >"$RUNNER_TEMP/signed/morse-hosts.statement.json"
fi
