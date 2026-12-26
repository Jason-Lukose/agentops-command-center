# The migrate image plus one migration that exists only in a check.
ARG BASE=agentops-migrate:local
FROM ${BASE}
ARG NAME
ARG SQL
USER 0
RUN mkdir "prisma/migrations/$NAME" && printf '%s\n' "$SQL" >"prisma/migrations/$NAME/migration.sql"
USER 1000:1000
