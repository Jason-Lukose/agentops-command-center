# Vulnerability decisions

`app/scripts/check-vulnerabilities.sh` scans the three images we build, the two database images the chart pins, and the two Envoy images the offline bundle ships. It fails on any HIGH or CRITICAL finding that has no decision here and in `.trivyignore.yaml`. CI runs it on every pull request and once a week.

Last reviewed: 2026-12-26, Trivy 0.77.0 with that day's database. A new scan can find new things.

## Fixed

The app images were on `node:24-bookworm-slim`. That digest was already current, so a newer one would not have helped, and Debian had no fixed package for any of these findings:

| Finding | Severity | Package |
|---|---|---|
| CVE-2023-45853 | CRITICAL | zlib1g |
| CVE-2025-69720 | HIGH | ncurses-base, ncurses-bin, libtinfo6 |
| CVE-2026-146838 | HIGH | libc6, libc-bin |
| CVE-2026-16742 | HIGH | libsystemd0, libudev1 |
| CVE-2026-41992 | HIGH | gzip |
| CVE-2026-54369 | HIGH | libacl1 |
| CVE-2026-91094 | HIGH | dpkg |
| CVE-2026-9538 | HIGH | perl-base |

**Decision: fix, 2026-12-26.** Images: web, worker, migrate. The base is now `node:24-alpine`, which has none of these packages. Its one finding, CVE-2026-124747 in BusyBox, is fixed by upgrading the package in `app/Dockerfile`. npm, which carried more findings, was already removed. All three now have no HIGH or CRITICAL finding.

The cost: Alpine uses musl instead of glibc, and Node.js calls its musl support experimental. The image checks, the web shutdown check, and the Compose smoke test passed on arm64. Also considered: `node:24-trixie-slim` had more findings. Distroless Debian had one, but has no shell, which the migrate command and the image checks use.

## Accepted, and not affected

These are in the official database images. Both digests are what their tags point to (checked 2026-12-26), so no rebuild is available yet. Building our own database images would fix the packages, but the project uses official images.

All of these decisions assume the chart's settings: PostgreSQL runs as user 70, both databases have a network policy that allows no outgoing connection, and only app pods can reach them. Running these images another way, or on a network plugin that ignores policies, needs a new look. The Compose file is for development only and is not covered.

### BusyBox

| Finding | Image | Package | Decision | Evidence or reason | Date | Ends |
|---|---|---|---|---|---|---|
| CVE-2026-124747 (HIGH) | postgres, redis | busybox, busybox-binsh, ssl_client | Not affected | The flaw is in `wget` resuming an FTP download. No entrypoint, chart command, or probe runs `wget`, and the pods may open no connections | 2026-12-26 | 2027-02-26 |
| CVE-2026-140044 (HIGH) | redis | busybox, busybox-binsh, ssl_client | Not affected | The flaw is in the web server service of the `busybox-extras-openrc` package. `apk info` lists neither that package nor OpenRC in the image | 2026-12-26 | 2027-02-26 |
| CVE-2026-38754 (HIGH) | redis | busybox, busybox-binsh, ssl_client | Accept | The BusyBox shell does run here, for the start command and probes. Their text is fixed by the chart and takes no input from the network. The worst published effect is a crash | 2026-12-26 | 2027-02-26 |

### Go standard library inside `gosu` (postgres image)

**Decision for every row below: not affected, 2026-12-26, ends 2027-03-26.** Image: postgres. File: `/usr/local/bin/gosu`, version 1.20, built with Go 1.24.6. Package: `stdlib`. Two separate reasons:

1. **The vulnerable code is not in use.** `govulncheck` 1.11.0 (`-mode=binary`) on the file from both the amd64 and arm64 images reports `Your code is affected by 0 vulnerabilities`. Each finding below has an entry in the Go vulnerability database, and none of its functions is called.
2. **`gosu` never runs in the chart.** The PostgreSQL entrypoint calls it only when started as root (`if [ "$(id -u)" = '0' ]`), and the chart starts it as user 70.

To check again, copy the file out and run the tool:

```bash
docker create --name gosu-check postgres@<digest from values.yaml>
docker cp gosu-check:/usr/local/bin/gosu . && docker rm gosu-check
govulncheck -mode=binary ./gosu
```

| Finding | Severity | Go database entry |
|---|---|---|
| CVE-2025-61726 | HIGH | GO-2026-4341 |
| CVE-2025-61729 | HIGH | GO-2025-4155 |
| CVE-2025-68121 | CRITICAL | GO-2026-4337 |
| CVE-2026-25679 | HIGH | GO-2026-4601 |
| CVE-2026-27145 | HIGH | GO-2026-5037 |
| CVE-2026-32280 | HIGH | GO-2026-4947 |
| CVE-2026-32281 | HIGH | GO-2026-4946 |
| CVE-2026-32283 | HIGH | GO-2026-4870 |
| CVE-2026-33811 | HIGH | GO-2026-4981 |
| CVE-2026-33814 | HIGH | GO-2026-4918 |
| CVE-2026-33818 | HIGH | GO-2026-5972 |
| CVE-2026-39820 | HIGH | GO-2026-4986 |
| CVE-2026-39821 | HIGH | GO-2026-5026 |
| CVE-2026-39822 | HIGH | GO-2026-4970 |
| CVE-2026-39836 | HIGH | GO-2026-4971 |
| CVE-2026-42499 | HIGH | GO-2026-4977 |
| CVE-2026-42504 | HIGH | GO-2026-5038 |
| CVE-2026-56853 | HIGH | GO-2026-6089 |
| CVE-2026-56858 | HIGH | GO-2026-6091 |
| CVE-2026-56859 | HIGH | GO-2026-6088 |
| CVE-2026-56860 | HIGH | GO-2026-6218 |
| CVE-2026-56862 | HIGH | GO-2026-6090 |
| CVE-2026-78667 | HIGH | GO-2026-6609 |
| CVE-2026-78669 | HIGH | GO-2026-6611 |
| CVE-2026-97031 | HIGH | GO-2026-6607 |
| CVE-2026-97044 | HIGH | GO-2026-7051 |
| CVE-2026-97048 | HIGH | GO-2026-7037 |
| CVE-2026-97049 | HIGH | GO-2026-7039 |
| CVE-2026-97053 | HIGH | GO-2026-7049 |
| CVE-2026-111943 | HIGH | GO-2026-6809 |

## Gateway images (offline bundle)

The chart does not install the gateway controller, but the offline bundle ships it. Envoy Gateway 1.10.1 (`gateway`) and the proxy it starts (`envoy`), both pinned in `deploy/bundle.sh`. Both are Envoy's images, so we cannot rebuild them; the fix is a newer Envoy Gateway release.

| Finding | Image | Package | Decision | Evidence | Date | Ends |
|---|---|---|---|---|---|---|
| CVE-2026-146838 (HIGH) | gateway, envoy | libc6 | Not affected | The overflow needs the CP1255 character set, which only the `yi_US` locale uses. Neither image has any locale data (`usr/lib/locale` is absent from `docker export`), though the conversion module is present | 2026-12-26 | 2027-02-26 |
| CVE-2026-136270 (HIGH) | envoy | libc6 | Not affected | Exploiting it means running a setuid program with a chosen environment. `docker export` shows no setuid, setgid, or capability-carrying file, and the image has no shell. Debian has a fixed package that Envoy has not picked up yet | 2026-12-26 | 2027-02-26 |

## What the scan does not see

- **Code bundled into one file.** The worker is bundled by esbuild, so Trivy cannot list its libraries. `npm audit` in CI covers them.
- **The Node.js program itself.** It is not installed as a package, so Trivy does not report it. It is updated by moving the base image digest.
- **Anything else you install beside the chart,** including a gateway controller other than the pinned one.
- **MEDIUM and LOW findings.**

## The scanner itself

In March 2026 attackers published malicious Trivy releases and moved existing tags ([GHSA-69fq-xp46-6x23](https://github.com/aquasecurity/trivy/security/advisories/GHSA-69fq-xp46-6x23), CVE-2026-33634). The script therefore runs Trivy by digest, and hands it image files instead of the Docker socket.

How `sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36` was verified on 2026-12-26:

1. Docker Hub and GitHub's registry serve this same digest for `0.77.0`.
2. Its signature names Trivy's release workflow at the `v0.77.0` tag, checked with cosign 3.1.7:

```bash
cosign verify ghcr.io/aquasecurity/trivy@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity https://github.com/aquasecurity/trivy/.github/workflows/reusable-release.yaml@refs/tags/v0.77.0
```

A signature proves which workflow built the image, not that the workflow was safe. The `v0.77.0` GitHub release is marked immutable, and its commit is signed.

## Changing a decision

1. Try to fix it first: a newer base digest, or removing the package.
2. Otherwise add a row here, and an entry in `.trivyignore.yaml` with `statement` and `expired_at`. For an image we build, use `.trivyignore.app.yaml`.
3. Name the package version in `purls`, so a different version needs a new decision.
