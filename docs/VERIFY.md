# Verify a release before you install it

The current release is **0.1.0**, published on 2026-12-26 by [this run](https://github.com/Jason-Lukose/agentops-command-center/actions/runs/51974687577). You need no account to download or verify it.

Each release has three images and the chart in GitHub's container registry, signed with [cosign](https://docs.sigstore.dev/) by the release workflow. There is no signing key to distribute or to steal: the signature names the workflow and tag that made it. You need cosign 3, `helm`, `docker`, and `jq`.

```bash
export VERSION=0.1.0
export REGISTRY=ghcr.io/jason-lukose
export SIGNER=(
  --certificate-identity "https://github.com/Jason-Lukose/agentops-command-center/.github/workflows/release.yml@refs/tags/v$VERSION"
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
)
```

## 1. The chart

```bash
cosign verify "${SIGNER[@]}" $REGISTRY/charts/agentops:$VERSION
```

Success prints the checks performed and exits 0. Anything else exits non-zero: do not install. Note the digest in the output, then pull exactly that. Helm puts the digest in the file name, so rename it:

```bash
helm pull oci://$REGISTRY/charts/agentops@sha256:<digest from above>
mv agentops@sha256-*.tgz agentops-$VERSION.tgz
```

## 2. The images

A verified chart names its images by digest, so verify those references and you have verified what will run:

```bash
helm show values agentops-$VERSION.tgz |
  sed -n 's/.*repository: "\([^"]*\)", tag: "", digest: "\([^"]*\)".*/\1@\2/p' |
  while read -r image; do
    cosign verify "${SIGNER[@]}" "$image" >/dev/null || echo "DO NOT INSTALL: $image"
  done
```

The chart also installs the official PostgreSQL and Redis images, pinned by digest. We do not sign those.

## 3. The software bill of materials

Each image has a signed SPDX list of its contents for each processor architecture, attached to that architecture's own digest:

```bash
IMAGE=$REGISTRY/agentops-web
DIGEST=$(docker buildx imagetools inspect --raw $IMAGE:$VERSION |
  jq -r '.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64") | .digest')
cosign verify-attestation "${SIGNER[@]}" --type spdxjson "$IMAGE@$DIGEST" |
  jq -r .payload | base64 -d | jq .predicate > web.spdx.json
```

The worker has two: the image's own, and `app/package-lock.json`, because its libraries are bundled into one file that a scanner cannot look inside. To read both:

```bash
cosign verify-attestation "${SIGNER[@]}" --type spdxjson "$REGISTRY/agentops-worker@<digest>" |
  jq -r .payload | while read -r payload; do
    echo "$payload" | base64 -d | jq -c '.predicate | {name, packages: (.packages | length)}'
  done
```

Known findings in these packages and what was decided about each are in [VULNERABILITIES.md](VULNERABILITIES.md).

## What this proves, and what it does not

- **Proves:** the file or image is the one the release workflow built from that tag, and it has not changed since.
- **Does not prove:** that the code is safe, or that the workflow or the GitHub account was not compromised.
- A tag can be moved to other content. A digest cannot, which is why the chart uses digests.
- The offline bundle is not signed. It has checksums, which show damage, not origin.

## For the maintainer: publishing a release

Publishing is public, and signatures are recorded in a public log that cannot be erased.

1. Set `version` and `appVersion` in `deploy/chart/Chart.yaml`, and merge.
2. Rehearse: `KEEP=1 COSIGN=$(command -v cosign) deploy/release.sh rehearse && deploy/release.sh install-test`.
3. `git tag v0.1.0 && git push origin v0.1.0`.
4. Follow this guide from a computer that is not logged in to the registry. In a public repository, the packages were public from the start.

The first push of a **new** image name can fail with `denied`, because both architectures try to create the package at once. Re-run one failed build job on its own, then **Re-run failed jobs**.

A published version is never overwritten. If a run fails, choose **Re-run failed jobs**, which continues where it stopped. If the chart was already pushed and the fix needs a code change, use a new version.
