# Morse pins

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE) [![CodeQL](https://github.com/trymorse/morse-pins/actions/workflows/github-code-scanning/codeql/badge.svg)](https://github.com/trymorse/morse-pins/actions/workflows/github-code-scanning/codeql)

These are the enclave measurements Morse's apps accept. Before the Morse app sends a sealed request, it checks the enclave's attestation against these files and refuses an enclave they do not list. This repository is a copy that Morse publishes so that anyone can see what the apps accept and when that changed.

To check the enclaves serving Morse's API against these pins, run `npx @askmorse/verify@<version>`, where `<version>` is a release of [morse-verifier](https://github.com/trymorse/morse-verifier). Its README says what it checks and how.

A bot makes each commit when Morse's private pins change. Its message says what was pinned or revoked, naming each image by its environment, release, and PCR0.

## Files

| File | What it pins |
|---|---|
| `enclave_pins.json` | Morse's own AWS Nitro enclave. One entry per image, with its `environment`, PCR0, PCR1, and PCR2. `prod` images serve Morse's apps, and `dev` images serve Morse's development environment. Morse's web app refuses an entry with `revoked: true`. |
| `phala_pins.json` | The Phala gateway: its identity, the releases and KMS builds it may run, and the dstack OS images it may run on. |
| `near_pins.json` | The NEAR AI Cloud gateway and model workloads: app ids, KMS roots, TD attributes, the Intel TCB statuses accepted, and the composes, OS images, and instances seen. |
| `tinfoil_pins.json` | Tinfoil's confidential model router: its hosts, each router release it may run by its AMD SEV-SNP measurement, the guest policy and VMPL, the lowest TCB accepted, and the chips seen. |
| `phala_model_pins.json` | The container images Phala's model servers ran, one entry per image digest. It records what ran. It does not approve anything. |
| `format_rules.json` | Attestation format rules (schema 1) for Morse's apps: announced format values and the app release that reads them, retired values, reviewed SNP report versions, and moved paths. |
| `v5/phala_pins.json` | `phala_pins.json` plus `kms_k256_pubkey`, the compressed secp256k1 root key of Phala's key service, which Phala's key service contract on Base lists beside the pinned `key_provider_id`. Every other field is the same as in `phala_pins.json`. Morse's installed apps read the files above, not this one. |
| `v6/phala_server_images.json` | The dstack OS images a Phala model server may boot: `version` 1 and `images`, each with a `name` and its 64-hex `os_image_hash`. |
| `v7/phala_server_images.json` | The dstack OS images a Phala model server may boot, with the Intel TDX boot registers each one measures: `version` 2 and `images`, each with a `name`, its 64-hex `os_image_hash`, and its 96-hex `mrtd`, `rtmr0`, `rtmr1` and `rtmr2`. An image has one entry per virtual machine shape, since `rtmr0` differs by shape. |
| `composes/<compose_hash>` | The measured `app_compose` of each pinned Phala gateway release, named by its sha256. |
| `pods/<environment>/pods.json` | The Ultra pods that fill the pod slots an enclave image's routes declare, for `dev` and for `prod`. Present only for an environment that has a pod list. [This repository's signer](#signed-statements) signs each as a `morse-pods-v1` statement. |
| `desktop-releases.json` | Morse's desktop app releases: one record per `desktop-vX.Y.Z` tag, with the source commit and the sha256 of each package. Records are only added. A release can be revoked, which replaces its record with `{"status": "revoked"}` for good, but never changed. Present once Morse has released a desktop app. [This repository's signer](#signed-statements) signs the newest 64 versions as a `morse-desktop-releases-v1` statement. |
| `morse_hosts_pins.json` | Boot measurements, launch files, and boot and model digests for Morse's own confidential GPU hosts. [This repository's signer](#signed-statements) signs it as a `morse-hosts-pins-v1` statement. |

## Signed statements

A signer runs in this repository, with the identity `https://github.com/trymorse/morse-pins/.github/workflows/sign.yml@refs/heads/main`. Morse's apps, `@askmorse/verify` and Morse's enclave trust this signer. Its workflow is public, so anyone can read what it signs. It signs with [Sigstore](https://www.sigstore.dev) keyless signing, logs to Rekor v2, and commits to the `statements/images` branch, with one directory per statement:

| Directory | What it holds |
|---|---|
| `dev/`, `prod/` | A `morse-enclave-pins-v1` statement per environment, listing that environment's images of `enclave_pins.json` |
| `vendor/` | A `morse-vendor-pins-v1` statement: the sha256 of the RFC 8785 (JCS) bytes of `phala_pins.json`, `near_pins.json`, `tinfoil_pins.json` and `phala_model_pins.json`, under `files`, keyed by `v4/<file>` |
| `vendor-v5/` | A `morse-vendor-pins-v5` statement hashing the same vendor pins files as `vendor/`, except that it hashes `v5/phala_pins.json` in place of `phala_pins.json`, keyed by that path |
| `vendor-v6/` | A `morse-vendor-pins-v6` statement hashing the files of `vendor-v5/` and `v6/phala_server_images.json` |
| `vendor-v7/` | A `morse-vendor-pins-v7` statement hashing the files of `vendor-v5/` and `v7/phala_server_images.json` |
| `morse-hosts/` | A `morse-hosts-pins-v1` statement: the sha256 of the RFC 8785 (JCS) bytes of `morse_hosts_pins.json` |
| `desktop/` | A `morse-desktop-releases-v1` statement listing the newest 64 versions of `desktop-releases.json`, revoked ones included. `latest.json` here holds the newest statement with its bundle |
| `pods-dev/`, `pods-prod/` | A `morse-pods-v1` statement per environment: the sha256 of the RFC 8785 (JCS) bytes of `pods/<environment>/pods.json`. Present only for an environment that has a pod list |

Each directory holds `<sequence>-<time>.statement.json`, its `<sequence>-<time>.sigstore.json` bundle, and `index.json`, which lists the statements newest first. Every statement names three values. `pins_commit` is the commit of this repository's `main` that was signed. `sequence` is the number of commits on `main` up to that commit, so it only grows. `time` is when the statement was written.

Morse's enclave hands its task keys only to an image that such a statement lists. The enclave and Morse's apps take newer vendor pins only from such a statement. The apps also refuse a statement whose `sequence` is below the one they last accepted, and one signed more than 7 days ago.

To check the newest vendor statement the apps read, and the files it hashes:

```bash
raw=https://raw.githubusercontent.com/trymorse/morse-pins
tip=$(git ls-remote https://github.com/trymorse/morse-pins refs/heads/statements/images | cut -f1)
name=$(curl -fsS "$raw/$tip/vendor-v5/index.json" | jq -r '.[0].statement | rtrimstr(".statement.json")')
curl -fsSo vendor.statement.json "$raw/$tip/$name.statement.json"
curl -fsSo vendor.sigstore.json "$raw/$tip/$name.sigstore.json"
commit=$(jq -r .pins_commit vendor.statement.json)
cosign verify-blob --bundle vendor.sigstore.json \
  --certificate-identity https://github.com/trymorse/morse-pins/.github/workflows/sign.yml@refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-github-workflow-sha "$commit" \
  vendor.statement.json
jq -r '.files | to_entries[] | "\(.value) \(.key)"' vendor.statement.json |
  while read -r sum key; do
    [ "$(curl -fsS "$raw/$commit/${key#v4/}" | jq -jcS . | sha256sum | cut -c1-64)" = "$sum" ] && echo "$key matches" || echo "$key DIFFERS"
  done
```

## Signed releases

Each release of this repository, tagged `signed-<sequence>-<time>`, carries statements signed by a second identity, `https://github.com/Watermark-Labs/pins/.github/workflows/sign.yml@refs/heads/main`, each with its Sigstore bundle, and the vendor pins files the statements hash. Morse's current apps and enclave do not take pins from a release and do not accept this identity; only older enclave images, since revoked, did. The identity names a workflow in Morse's private pins repository. Match it as a string, because the page it names does not open for the public.

| Asset | What it holds |
|---|---|
| `vendor.statement.json` | A `morse-vendor-pins-v1` statement, as in `vendor/` above |
| `formats.statement.json` | A `morse-format-rules-v1` statement: the sha256 of the RFC 8785 (JCS) bytes of `format_rules.json`, under `files`, keyed by `v4/format_rules.json` |
| `dev.statement.json`, `prod.statement.json` | A `morse-enclave-pins-v1` statement per environment: the enclave images of `enclave_pins.json` for that environment |
| `<name>.sigstore.json` | The Sigstore bundle that signs `<name>.statement.json` |
| `phala_pins.json`, `near_pins.json`, `tinfoil_pins.json`, `phala_model_pins.json`, `format_rules.json` | The files `vendor.statement.json` and `formats.statement.json` hash, byte for byte as the release's `main` commit holds them |

In a release's statements, `pins_commit` and `sequence` refer to the private pins repository's `main`, not this one.

## Check Morse's enclave

Each `prod` entry in `enclave_pins.json` names its source by `tag`, a tag of [morse-enclave](https://github.com/trymorse/morse-enclave). Check out that tag, rebuild the image as its README describes, and compare your PCR0, PCR1, and PCR2 with the entry's. A `dev` entry's `tag` names only the release that Morse's code had last reached when it built the image, so several `dev` entries can share a tag, and morse-enclave's tag of that name is not their source. Morse does not publish the source of a `dev` image, so nobody can rebuild one.

Morse pins a release's `prod` image before it publishes the release's source, so the newest `prod` entry can name a tag that morse-enclave does not have yet. The tag appears when that release publishes. The commit a tag names in morse-enclave lists the image's PCR0, PCR1, and PCR2 in its message.

Pull requests here are internal-only, and Morse does not merge one from outside. Issues are welcome. See `CONTRIBUTING.md`. To report a security problem, follow `SECURITY.md`.

### Images with no source

Some `prod` entries have no source in morse-enclave, so nobody can rebuild them. Morse revoked each of them, so each has `revoked: true`:

| Tags | Why there is no source |
|---|---|
| `v0.6.26` to `v0.6.34-pins-98a1f4d`, 10 images | Morse ran them before it began publishing its enclave source. Revoked after a check found no live enclave runs them. Both live enclaves ran `v2026.11.12` |
| `v2026.10.0`, `v2026.10.0-pins-5e31f2f`, `v2026.10.0-pins-fe4f2f6`, `v2026.10.0-pins-60db229` | morse-enclave's published history starts at `v2026.10.1`. Revoked on 2026-10-29 |
| `v2026.11.6-pins-4e80ccd` | A build of `v2026.11.6` that morse-enclave never published. It published other builds of `v2026.11.6`. Revoked after a check found no live enclave runs it. Both live enclaves ran `v2026.11.12` |

### Images before v2026.11.13

Morse revoked every `prod` image older than `v2026.11.13`, 53 images from `v2026.10.1` to `v2026.11.12-pins-1646b29`, so each has `revoked: true`. Their source stays published, so they can still be rebuilt. The images up to `v2026.11.3-pins-4da2431` check no signed pins, and the later ones trust the identity that signs [releases](#signed-releases) rather than this repository's signer. Revoked after a check found no live enclave runs them. Both live enclaves ran `v2026.11.14-pins-a6556e9`.

Two of them first named tags that morse-enclave never had. Their `tag` now names the tag morse-enclave published the same image under, with the same PCR0, PCR1, and PCR2: `v2026.11.5-pins-63885db` is now `v2026.11.5-pins-bc1949f`, and `v2026.11.6-pins-37e46d6` is now `v2026.11.6-pins-927960a`.

### Replaced images

A commit here titled `Replace prod image <tag>` means Morse pinned a new image under a tag the file already listed, and removed the image it listed before. Morse pins the next release's image while the release is still a draft. When the draft changes before it ships, Morse builds it again and the new image replaces the old one under the same tag. The replaced image is gone from the file, so Morse's apps refuse it, and the commit's diff shows its PCRs. Only the image the file lists when the release ships has its source published under that tag.

## License

Morse releases the `*_pins.json` files under the MIT License. See `LICENSE`. The files in `composes` are Phala's release manifests, copied exactly as measured. Morse did not write them, so `LICENSE` does not cover them.
