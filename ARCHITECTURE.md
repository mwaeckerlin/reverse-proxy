# mwaeckerlin/reverse-proxy architecture

| Entry | Value |
| --- | --- |
| Subject | Image `mwaeckerlin/reverse-proxy`, its rules and its build |
| Reader | Administrator, developer |
| Basis | Source, [FEATURES.md](FEATURES.md) and [TESTS.md](TESTS.md) of this repository |
| Date | 2026-11-29 |

## 1. Introduction and Goals

The image is the entry point of a cloud: it takes every HTTP and HTTPS request on one port each and forwards or redirects it by host name and path to services that are not reachable from outside.

### 1.1 Requirements overview

Rules forward a host and base path to an internal service or redirect it to a public address (F1 to F3), from the environment, from a file or from both (F4 to F6), and a change of the file or of a certificate reloads the proxy (F7). Invalid rules are skipped (F8), unknown hosts and stopped backends get their own pages (F9), basic authentication comes from a file or from the environment (F10, F18), a sign-in at the [identity provider](#identity-provider) through an [oauth2-proxy](#oauth2-proxy) protects a host or base path and passes its user to the backend, and forged user headers of clients are removed (F22, F23), backend redirects are rewritten (F11), security headers are set once (F12), HTTPS with certificates of the [certificate authority](#certificate-authority) and DH parameters made at the first start (F13, F14), limits and timeouts from the environment (F19), the header `X-Robots-Tag` for unconfigured hosts from the environment (F21). The image starts without a command, is [headless](#headless), is published for amd64 and arm64 and its compose file publishes the ports on every address of the host unless `BIND_ADDRESS` names one (F15 to F17, F20).

### 1.2 Quality goals

| Priority | Goal | Meaning here |
| --- | --- | --- |
| 1 | Availability | An invalid rule or value never stops the proxy; the other rules stay in effect |
| 2 | Security | Headers set by one layer, HTTPS with HSTS, no value that adds a directive, no shell |
| 3 | Operability | Routing changes at start or on a file change, without a build |

### 1.3 Stakeholders

| Role | Expectation |
| --- | --- |
| Administrator | Writes the rules, shares the certificate volumes with `mwaeckerlin/letsencrypt` |
| Visitor | Reaches the public host over HTTPS |
| Backend service | Receives the forwarded request on the internal network |
| Developer | Changes the image and runs `npm test` |

## 2. Architecture Constraints

The constraints come from the image family and from the web server software.

### 2.1 Technical constraints

The [web server software](#web-server) cannot read its configuration from the environment, so the program `run-nginx`, compiled from `run-nginx.cpp`, renders `/etc/nginx` from `/etc/nginx.template` at start. The delivered image starts from `mwaeckerlin/nginx` and then from the [runtime base](#runtime-base); besides `nginx` it carries `inotifywait` to watch files and `openssl` to make DH parameters. The proxy runs unprivileged and listens on 8080 and 8443.

### 2.2 Organisational constraints

The rules of the image family apply to every image of this repository: `master` is the only branch, a version number is never written into a Dockerfile, a setting of the operator is an environment variable with a default, and every image is built and published by the reusable workflow `docker-image.yml` of `mwaeckerlin/scratch`.

## 3. Context and Scope

The image is one container between the public network and the networks of its backends.

### 3.1 Business context

![Business context](architecture-context.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml architecture-context
left to right direction
actor "Visitor" as visitor
actor "Administrator" as admin
package "mwaeckerlin" {
  component "mwaeckerlin/reverse-proxy" as proxy
  component "mwaeckerlin/letsencrypt" as le
}
package "Backends" {
  node "Internal service" as backend
}
package "Certificate authority" {
  node "[[#certificate-authority ACME server]]" as acme
}
package "Identity provider" {
  node "[[#identity-provider OIDC issuer]]" as idp
}
package "oauth2-proxy project" {
  component "[[#oauth2-proxy oauth2-proxy]]" as oauth2
}
visitor --> proxy : HTTP 8080, HTTPS 8443
visitor --> idp : sign-in
admin --> proxy : FORWARD, REDIRECT,\nOIDC_AUTH, file
proxy --> backend : forwarded request,\nX-Auth-Request-User
proxy --> oauth2 : auth_request, /oauth2/
oauth2 --> idp : OIDC
le --> acme : ACME
le --> proxy : /etc/letsencrypt, /acme
@enduml
```

</details>

### 3.2 Technical context

| Interface | Protocol or form | Direction | Features |
| --- | --- | --- | --- |
| Port 8080 | HTTP; with `FORWARDED_TRUSTED_NETWORKS` the client address from `X-Forwarded-For` of a listed proxy | in | F1 to F3, F9, F13, F25 |
| Port 8443 | HTTPS; with `FORWARDED_TRUSTED_NETWORKS` as on 8080 | in | F13, F12, F25 |
| Port 18080 | PROXY protocol header v1 or v2, then HTTP as on 8080; with `PROXY_PROTOCOL=yes` | in | F24 |
| Port 18443 | PROXY protocol header v1 or v2, then HTTPS as on 8443; with `PROXY_PROTOCOL=yes` | in | F24 |
| Backend | HTTP to `host:port/base` | out | F1, F11 |
| Environment at start | `FORWARD`, `REDIRECT`, `BASIC_AUTH`, limits | in | F4, F18, F19 |
| `/config/reverse-proxy.conf` | rule file, watched | in | F5, F7 |
| `/etc/letsencrypt`, `/acme` | certificates, ACME challenge | in | F13, F14 |
| `/etc/nginx/basic-auth` | htpasswd files | in | F10 |
| oauth2-proxy | HTTP, `/oauth2/auth` per request, `/oauth2/` for sign-in and sign-out | out | F22 |
| Environment at start | `OIDC_AUTH`, `OIDC_AUTH_STRIP_HEADERS` | in | F22, F23 |

## 4. Solution Strategy

- `run-nginx` merges the rules of the environment and of the file, the file winning for the same host, skips every invalid rule with a warning, renders the configuration and starts `nginx`.
- `inotifywait` watches `/config` and `/etc/letsencrypt/live`; a change renders the configuration again and reloads `nginx`.
- The proxy is the one layer for the security headers; it replaces the copies of the backends.

## 5. Building Block View

The building blocks are the stages of the Dockerfile and what they leave in the delivered image.

### 5.1 Whitebox of the image

![Building blocks](architecture-building-blocks.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml architecture-building-blocks
package "mwaeckerlin" {
  package "Build stages" {
    component "stage build\ng++ run-nginx.cpp" as build
    component "stage assemble\nFROM mwaeckerlin/nginx" as assemble
  }
  package "Delivered image" {
    component "/usr/bin/run-nginx" as run
    component "[[#web-server nginx]]" as nginx
    component "inotifywait, openssl" as tools
    artifact "/etc/nginx.template" as template
  }
}
build --> run
assemble --> nginx
assemble --> template : conf/
run --> template : renders /etc/nginx
run --> nginx : start, reload
run --> tools : watch, dhparam
@enduml
```

</details>

| Block | Responsibility | Source |
| --- | --- | --- |
| `run-nginx` | Reads the rules, validates them, renders `/etc/nginx`, makes DH parameters, starts and reloads `nginx` | `run-nginx.cpp` |
| `/etc/nginx.template` | Proxy settings, HSTS, locations | `conf/` |
| `nginx` | Serves and forwards the requests | [web server software](#web-server), from `mwaeckerlin/nginx` |

## 6. Runtime View

The runs below are the ones the e2e tests walk.

### 6.1 Start

1. `run-nginx` creates the DH parameters on `DHPARAM_FILE` when the file is missing.
2. It reads `FORWARD`, `REDIRECT` and `/config/reverse-proxy.conf`, skips invalid rules, writes one server per host and starts `nginx`.

### 6.2 Request

A request arrives on 8080. With a certificate for the host it is redirected to 8443; there `nginx` checks basic authentication where a file or an entry exists and forwards the request to the backend, or redirects it. A missing backend gets the maintenance page.

### 6.3 Sign-in

On a location that an `OIDC_AUTH` entry protects, `nginx` asks the oauth2-proxy at `/oauth2/auth` before it forwards a request. Without a session the answer is 401, and `nginx` hands the request to `/oauth2/start` of the oauth2-proxy, which sends the browser to the identity provider. After the sign-in the identity provider returns to `/oauth2/callback`, the oauth2-proxy sets the session cookie and sends the browser back to the page it asked for. Every later request passes `/oauth2/auth`, which answers 202 with the user, email and groups, or 403 for a user outside the groups of the entry; `nginx` sets these three headers on the forwarded request, in place of any copy of the client.

### 6.4 Certificate

`mwaeckerlin/letsencrypt` answers the challenge of the [certificate authority](#certificate-authority) through `/acme` and writes the certificate into `/etc/letsencrypt/live`; `inotifywait` reports the change and `run-nginx` reloads `nginx` with HTTPS for that host.

## 7. Deployment View

The image is built and published by the workflow of the family and runs as one container.

### 7.1 Build and publication

A push to `master`, a manual start and the hourly check start `.github/workflows/docker.yml`, which calls the reusable workflow `docker-image.yml` of `mwaeckerlin/scratch`. The workflow builds every image of the compose file on one runner of the [source hosting and CI](#source-hosting) per architecture, amd64 and arm64, runs `npm test` there, pushes the tested image under an architecture tag to the [container registry](#container-registry) and then joins the architectures under the tags `latest`, `YYYYMMDD`, `<version>` and `<version>-YYYYMMDD`, the version read from `package.json`. The hourly check builds only when a parent image or a download changed, or when the published image is a week old. The submodule `letsencrypt` is published by its own repository.

Architecture tags include the GitHub run ID: `latest-run<run-id>-amd64` and `latest-run<run-id>-arm64`. Other image variants use the same pattern. These staging tags remain in the registry after publication; the published runtime tags keep their existing names.

![Build and publication](architecture-deployment.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml architecture-deployment
left to right direction
package "mwaeckerlin" {
  artifact "Dockerfile\ndocker-compose.yml" as src
  component "docker-image.yml\nof mwaeckerlin/scratch" as wf
}
package "Source hosting and CI" {
  node "[[#source-hosting runner amd64]]" as amd64
  node "[[#source-hosting runner arm64]]" as arm64
}
package "Container registry" {
  artifact "[[#container-registry mwaeckerlin/reverse-proxy]]\nlatest, <version>, YYYYMMDD" as img
}
src --> wf : push to master,\nhourly check
wf --> amd64 : build, npm test
amd64 --> img : latest-run<run-id>-amd64
wf --> arm64 : build, npm test
arm64 --> img : latest-run<run-id>-arm64
@enduml
```

</details>

### 7.2 Operation

| Element | Value |
| --- | --- |
| Ports | 8080 and 8443, for example `80:8080` and `443:8443`, published on every address of the host, or on the one address `BIND_ADDRESS` names; with `PROXY_PROTOCOL=yes` also 18080 and 18443, for the load balancer in front alone |
| Volumes | `/etc/letsencrypt` and `/acme`, shared with `mwaeckerlin/letsencrypt`; `/config` and `/etc/nginx/basic-auth`, optional |
| User | `somebody` of the [runtime base](#runtime-base) |
| Networks | one network per backend, shared with that backend only |
| Secrets | htpasswd entries in `BASIC_AUTH`, or in the file of `BASIC_AUTH_FILE`, such as a docker secret; the client secret and the cookie secret of the OIDC sign-in belong to the oauth2-proxy, as docker secrets |
| oauth2-proxy | optional, one container beside the proxy on a network of its own, which serves every host with an `OIDC_AUTH` entry |

## 8. Cross-cutting Concepts

The concepts below apply to every building block.

### 8.1 Security

Rule tokens, realms, basic authentication entries, OIDC entries, limits, timeouts and `X_ROBOTS_TAG` are validated before they reach the configuration; an invalid one is skipped or replaced by its default with a warning (F8, F10, F18, F19, F21, F22, F23). The user headers `X-Auth-Request-User`, `X-Auth-Request-Email` and `X-Auth-Request-Groups` come only from the oauth2-proxy; a client's copies of these and of the other user headers are replaced on locations with OIDC, always removed on every other location of a host with OIDC and, once `OIDC_AUTH` holds a valid entry, removed on the other hosts by default. No backend of a host with OIDC receives the session cookies of the oauth2-proxy. Every server answers a path with a dot segment with 400, because nginx chooses the location by the normalised path and forwards the path as sent. The README states the trade-off of every security relevant default, the unlimited body size and the long timeouts among them.

### 8.2 Tests

`npm test` runs the docs contract, the compose contract, the image contract, the configuration contract and three e2e stacks: `tests/e2e/` with one proxy per configuration source, `tests/e2e-https/` with a local ACME test server, and `tests/e2e-oidc/` with Authentik, an oauth2-proxy and Playwright in Chromium and Firefox. [TESTS.md](TESTS.md) lists every test with its feature.

## 9. Architecture Decisions

The decisions below shape the Dockerfile and `run-nginx`.

### 9.1 Rules at start

The routing is configured at start and on a file change, never by build arguments, so one published image serves every installation.

### 9.2 DH parameters at start

The parameters are not built into the image, so no two installations share them; they are made once and kept on `DHPARAM_FILE`.

### 9.3 OIDC through an oauth2-proxy

Software that speaks OIDC signs in at the identity provider itself. For software that cannot, the proxy asks an oauth2-proxy with `auth_request`, so the image itself carries no OIDC client, no session store and no secret. One oauth2-proxy serves every host of a proxy, because it builds the callback from the host of the request.

### 9.4 Basic authentication or OIDC

A location protected by basic authentication refuses an OIDC entry with a warning and keeps its basic authentication: both on one location would ask the visitor twice and send both answers through the same `401`.

## 10. Quality Requirements

The scenarios below are measured by the tests named.

### 10.1 Quality scenarios

| Scenario | Expected result | Test |
| --- | --- | --- |
| A rule with an invalid character | skipped, the rules after it work | `test_invalid_config.py` |
| The rule file changes | the new route works without a restart | `test_reload.py` |
| A certificate appears | the host is served over HTTPS | `tests/e2e-https/test_https.py` |
| A timeout carries a directive | the default applies | `test_limits.py` |

## 11. Risks and Technical Debt

Where an operator decides a risk, the README names it as well.

### 11.1 Unlimited body and long timeouts

`CLIENT_MAX_BODY_SIZE=0` and the timeouts of up to a day let a client hold resources that long.

### 11.2 Scripts outside the pipeline

`deploy.sh` and `test.sh` call `docker-compose`, carry the version `1.0.0` and stand outside the npm scripts and the workflow; whether they stay is open in [TODO.md](TODO.md).

## 12. Glossary

The terms of this document and the providers of its external dependencies.

### 12.1 Terms

| Term | Meaning |
| --- | --- |
| <a id="headless"></a>Headless | The delivered image carries no shell, no interpreter and no package manager, only the program it runs and its libraries |
| <a id="build-stage"></a>Build stage | A `FROM` stage of the Dockerfile that compiles or collects files and is not part of the delivered image |
| <a id="runtime-base"></a>Runtime base | `mwaeckerlin/scratch`, the empty image with the users of the family that every delivered image of the family starts from |

### 12.2 Logical designations

The external dependencies stand under their function in this document; the table names who provides them.

| Logical designation | Description | Company in the UK | Company in Switzerland |
| --- | --- | --- | --- |
| <a id="source-hosting"></a>Source hosting and CI | Holds the git repository and runs the workflow on its runners for amd64 and arm64 | GitHub, Inc. | GitHub, Inc. |
| <a id="container-registry"></a>Container registry | Serves the published images and the parent images a build pulls | Docker, Inc. | Docker, Inc. |
| <a id="web-server"></a>Web server software | The program `nginx` of `mwaeckerlin/nginx` | F5, Inc. | F5, Inc. |
| <a id="certificate-authority"></a>Certificate authority | Issues the certificates over ACME to `mwaeckerlin/letsencrypt` | Internet Security Research Group | Internet Security Research Group |
| <a id="identity-provider"></a>Identity provider | Signs the users in over OpenID Connect; Authentik in the README and in the tests | Authentik Security Inc. | Authentik Security Inc. |
| <a id="oauth2-proxy"></a>oauth2-proxy | Holds the OIDC client and the sessions, answers the checks of `nginx`, image `quay.io/oauth2-proxy/oauth2-proxy` | oauth2-proxy open source project | oauth2-proxy open source project |
