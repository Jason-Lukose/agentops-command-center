# ADR 0004: Two small images from one Dockerfile

Date: 2026-12-25. Status: accepted. Task 1.10, requirement K-01.

## Options
1. One image with all packages, started with a different command for web and worker.
2. Two images from one Dockerfile, each holding only compiled output.
3. A distroless base image.

## Decision
Option 2, on the official Node.js 24 image pinned by digest. It was `node:24-bookworm-slim` until Milestone 5 and is `node:24-alpine` since 2026-12-26 ([ADR 0010](0010-supply-chain.md)).

- **Web:** Next.js standalone output.
- **Worker:** one bundled file made by esbuild, so it needs no `node_modules`, TypeScript, or `tsx`.
- **Both:** run as numeric user 1000 on a read-only filesystem with all Linux capabilities dropped. npm is removed.
- `.dockerignore` is an allow list, so a local `.env` never reaches the build.
- The Next.js image optimization endpoint is off. The app does not use it, and several advisories involved it.

## Evidence
`scripts/check-images.sh` (images) and `scripts/check-web-shutdown.sh` (SIGTERM).

## Downside accepted
A pinned digest gets no security updates until someone changes it. CI scans the images weekly to catch that. The base keeps a shell, which helps debugging but is more to attack than distroless.
