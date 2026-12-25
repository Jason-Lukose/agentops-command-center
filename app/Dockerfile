# Two images from one build: --target web and --target worker.
# Pinned by digest, because a tag can be moved to different content.
FROM node:24-bookworm-slim@sha256:57701ab7c5e907b8a28c043c4ae5dad66156fc2016bc05602f07d688cf2c0202 AS base
WORKDIR /app
ENV NEXT_TELEMETRY_DISABLED=1

FROM base AS build
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY . .
# prisma generate reads this but never connects. It is not in the final images.
RUN DATABASE_URL=postgresql://build:build@localhost/build npm run db:generate
RUN BUILD_STANDALONE=1 npm run build && npm run build:worker

FROM base AS runtime
ENV NODE_ENV=production
# The app never needs npm, and leaving it out removes its packages from scans.
RUN rm -rf /usr/local/lib/node_modules /usr/local/bin/npm /usr/local/bin/npx /opt/yarn* /usr/local/bin/yarn*
# A number, not a name: Kubernetes runAsNonRoot can only verify a number.
USER 1000:1000

FROM runtime AS web
ENV HOSTNAME=0.0.0.0 PORT=3000
COPY --from=build /app/.next/standalone ./
COPY --from=build /app/.next/static ./.next/static
COPY --from=build /app/public ./public
EXPOSE 3000
# node is started directly so that it receives SIGTERM itself.
CMD ["node", "server.js"]

FROM runtime AS worker
COPY --from=build /app/dist/worker.js ./worker.js
EXPOSE 8081
CMD ["node", "worker.js"]
