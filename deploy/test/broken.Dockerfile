# A release that cannot start: the process exits at once.
ARG BASE
FROM ${BASE}
CMD ["node", "-e", "process.exit(1)"]
