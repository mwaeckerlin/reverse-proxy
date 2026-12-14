# Open Tasks

One line per task, newest on top: date, status, who asked. An entry is removed when the task is implemented, entered in [FEATURES.md](FEATURES.md), tested green and entered in [TESTS.md](TESTS.md).

## Maintainer orders

- 2026-11-29, open, later as separate work in each project, session mwaeckerlin: let the tools behind the OIDC forward-auth (F22) accept it
    - `vscode`: the image starts code-server with `--auth password` and exits without `PASSWORD`; it needs a setting for `--auth none` behind the proxy
    - `opencode`: `/alert` with its Bearer token stays outside OIDC with the entry `<host>/alert off`; its deployment documentation names that entry
    - `openclaw`: `OPENCLAW_GATEWAY_AUTH_MODE=trusted-proxy` needs its user-header setting and `OPENCLAW_TRUSTED_PROXIES_JSON` with the proxy address; the alert relay needs `token` mode

- 2026-11-30, open, session mwaeckerlin: test isolation across checkouts: the test stacks build the shared tags `mwaeckerlin/nginx` and `mwaeckerlin/reverse-proxy`, so two checkouts testing at once overwrite each other's image; a per-checkout tag needs a build argument for the base image of the Dockerfile
- 2026-10-30, open, decision of Marc: `deploy.sh` and `test.sh` call `docker-compose`, write the version `1.0.0` into the script and stand outside the npm scripts and the pipeline; keep or remove

## Follow-up work

- 2026-12-14, open, priority 1, release review of development/coder: the tests pin `mcr.microsoft.com/playwright/python:v1.60.0-noble` with `playwright==1.60.0` in `tests/e2e-oidc/runner/`, `python:3.12-slim` in `tests/e2e/`, `tests/e2e-https/` and `tests/e2e-oidc/echo/`, and `php:8-fpm-alpine` in `tests/e2e/docker-compose.yml` and `tests/e2e-https/docker-compose.yml`; unpin them, resolving the Playwright image and the pip version of `playwright` together so both name the same release
