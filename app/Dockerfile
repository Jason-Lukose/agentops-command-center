# Three images from one build: --target web, worker, or migrate.
# Pinned by digest, because a tag can be moved to different content.
# Alpine, because the Debian image carried high findings with no fix (docs/VULNERABILITIES.md).
FROM node:24-alpine@sha256:deb5d6677935319519001805859a80efb24b45a7e9e291f574809f3b938eba6f AS base
WORKDIR /app
ENV NEXT_TELEMETRY_DISABLED=1

FROM base AS build
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY . .
# prisma generate reads this but never connects. It is not in the final images.
RUN DATABASE_URL=postgresql://build:build@localhost/build npm run db:generate
RUN BUILD_STANDALONE=1 npm run build && npm run build:worker && npm run build:seed

# Only the migration tool, at the versions in package-lock.json.
FROM build AS migrate-deps
RUN node -e "const p=require('./package.json'),keep=['prisma','@prisma/config','dotenv'];const all={...p.dependencies,...p.devDependencies};p.dependencies=Object.fromEntries(keep.filter(k=>all[k]).map(k=>[k,all[k]]));delete p.devDependencies;require('fs').writeFileSync('package.json',JSON.stringify(p))" \
  && npm prune --no-audit --no-fund

FROM base AS runtime
ENV NODE_ENV=production
# The base image has a BusyBox with a high finding (CVE-2026-124747) and a fixed
# package. A version floor, so a later base never gets downgraded.
RUN apk add --no-cache 'busybox>=1.38.0-r12' 'busybox-binsh>=1.38.0-r12' 'ssl_client>=1.38.0-r12'
# The app never needs npm, and leaving it out removes its packages from scans.
RUN rm -rf /usr/local/lib/node_modules /usr/local/bin/npm /usr/local/bin/npx /opt/yarn* /usr/local/bin/yarn*
# A number, not a name: Kubernetes runAsNonRoot can only verify a number.
USER 1000:1000

FROM runtime AS web
ENV HOSTNAME=0.0.0.0 PORT=3000
COPY --from=build /app/.next/standalone ./
COPY --from=build /app/.next/static ./.next/static
COPY --from=build /app/public ./public
# 9464 serves metrics. It is for inside the cluster only.
EXPOSE 3000 9464
# node is started directly so that it receives SIGTERM itself.
CMD ["node", "server.js"]

FROM runtime AS worker
COPY --from=build /app/dist/worker.js ./worker.js
EXPOSE 8081
CMD ["node", "worker.js"]

# Runs once per install or upgrade, never in the web or worker pods (K-15).
FROM runtime AS migrate
COPY --from=migrate-deps /app/node_modules ./node_modules
COPY --from=build /app/dist/seed.js ./seed.js
COPY prisma.config.ts ./
COPY prisma/schema.prisma ./prisma/
COPY prisma/migrations ./prisma/migrations
# Demo data is only ever added to an empty database.
CMD ["sh", "-c", "node node_modules/prisma/build/index.js migrate deploy && if [ -n \"$SEED_DEMO_DATA\" ]; then SEED_ONLY_IF_EMPTY=1 node seed.js; fi"]
