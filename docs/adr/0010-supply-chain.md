# ADR 0010: Scanning, signing, and offline installs

Date: 2026-12-26. Status: accepted. Tasks 5.1 to 5.3, requirements K-21 to K-23.

## Decision

| Topic | Choice | Instead of |
|---|---|---|
| App base image | Alpine | Debian slim, which had 8 high or critical findings with no fixed package. Distroless, which has no shell for the migration command and the image checks |
| Findings | CI fails on any high or critical finding without a written decision. Every decision ends on a date and names the package version | A report nobody has to answer, or a permanent ignore list |
| Scanner | Trivy by digest, given image files | A tag, which attackers moved in March 2026, or access to the Docker socket |
| Registry | GitHub's, with the workflow's own token | Docker Hub, which needs another account and secret, and limits pulls |
| Signing | Keyless, tied to the release workflow and tag | A long-lived private key that someone must store and rotate |
| Chart images | Pinned by digest when the chart is packaged | Tags, which can later point at something else |
| Architectures | amd64 and arm64, each built on its own free runner | Emulation, which is slow |
| Offline install | One archive per architecture. Its installer pushes to the customer's registry | Loading images onto each node by hand, which is lost when a node is replaced |

## Downside accepted
- Alpine uses musl, and Node.js calls its musl support experimental.
- "Not affected" is a judgment. Each one lists its evidence and expires, so it has to be made again.
- Keyless signatures are written to a public log that cannot be edited. They show the repository, workflow, and tag.
- A signature proves which workflow built an image, not that the code is good.
- The offline archive has a checksum but no signature.
- The release workflow scans but does not repeat the full test suite. Tag only a commit whose CI is green.
