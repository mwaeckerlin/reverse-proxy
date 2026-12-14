# tests/run-oidc-e2e.sh passes the version of the newest Authentik release
ARG AUTHENTIK_VERSION
FROM ghcr.io/goauthentik/server:${AUTHENTIK_VERSION:?}
COPY --chown=1000:1000 blueprints /blueprints/custom
USER 1000:1000
