# Docker Image: Virtual Hosts Reverse Proxy

This is a reverse proxy that listens for HTTP and HTTPS on a single incoming port, then redirects according to the URL, namely the domain name and/or path, to any internal, not globally visible server. This is for use in a cloud, such as docker swarm or kubernetes.

For using SSL, the service expects SSL-Certificates in `/etc/letsencrypt/live`, so you should run [mwaeckerlin/letsencrypt](https://github.com/mwaeckerlin/letsencrypt) in a separate container, share its challenge directory with the proxy at `/acme/.well-known/acme-challenge`, which the proxy serves under `/.well-known/acme-challenge/`, and mount a common `/etc/letsencrypt/live`. Every other path below `/.well-known/` goes to the backend, as Nextcloud needs it for `webfinger`, `nodeinfo`, `caldav` and `carddav`. If a file in `/etc/letsencrypt/live` changes, the reverse proxy is reloaded immediately and uses the new certificates.

The image is highly optimized: there are only three executables in the image — `nginx` the webserver, `inotifywait` to watch for changes, and a small C++ program `run-nginx` that renders the configuration from the environment and the optional configuration file, starts nginx, and reloads it whenever the configuration or the certificates change. There is no shell in the container, so the image is around 10 MB including your configuration.

## Configuration

The reverse proxy does two things:

- **forward** a request to another (cloud-internal) service, or
- **redirect** a URL to another (public) location.

Configuration is applied **at instantiation** (container start) — nginx itself cannot be configured from environment variables, `run-nginx` renders the nginx configuration for it. You do **not** need to rebuild the image to change the routing.

There are two configuration sources, and they can be combined:

1. The environment variables `FORWARD` and `REDIRECT`.
2. A mounted configuration file `/config/reverse-proxy.conf`.

Both sources are merged. If the same source host is defined in both, the **file wins**. The configuration file is watched: editing it reloads nginx automatically, just like a certificate change.

### Environment variables

`FORWARD` and `REDIRECT` each contain one rule per line, `<source> <target>`:

```yaml
environment:
  FORWARD: |-
    localhost      localserver:8080
    example.com    backend:4000
  REDIRECT: |-
    old.example.com   example.com
```

### Configuration file

`/config/reverse-proxy.conf` holds one rule per line, with the verb as the first word (blank lines and `#` comments are ignored):

```text
forward   localhost     localserver:8080
forward   example.com   backend:4000
redirect  old.example.com   example.com
```

### Source and target format

- **source**: the externally visible domain name with an optional base path, `domain` or `domain/base`. Requests to `www.<domain>` are redirected to `<domain>`. A base path is forwarded with and without the trailing slash: `/base` and every path below `/base/` go to the same target under the same authentication. A request to `/base` gets no redirect to `/base/`, so a client that posts to `/base`, such as Alertmanager or Grafana, reaches the backend. `/basex` is no path below `/base` and takes the rule of the host.
- **target** of a forward: an internal host with optional scheme, port and base path, `host`, `host:port` or `[scheme://]host:port/base`. The target is usually not public, only reachable inside the cloud.
- **target** of a redirect: the public URL to redirect to.

Rule tokens are validated: only letters, digits and `._:/-` are accepted, and the host part must not be empty. An invalid rule is ignored with a warning in the container log; all other rules stay in effect.

An unconfigured host answers with the *not found* page; a configured forward whose backend is unreachable answers with the *maintenance* page. Both pages exist in English and German, and a browser in another language gets the English one.

A request whose path holds a dot segment answers 400: `.` or `..` after `/` or `\`, followed by `/`, `\`, `;`, `?` or the end of the path, also percent encoded as `%2e`, `%2f`, `%5c` or `%3b`. A backslash counts because URL parsers read it as `/`, a semicolon because servlet containers drop what follows it in a path segment. Dots that form no segment, such as `/a..b`, `/.well-known/` or `?next=/../y` in the query, pass. nginx chooses the rule by the normalised path, while the backend receives the path as the client sent it, so `/session/../alert/x` would otherwise take the rule of `/alert/`, without the sign-in or basic authentication of `/`, and reach `/session` of a backend that routes the raw path.

### Basic authentication

To protect a forwarded host with HTTP basic-auth, mount a htpasswd file at `/etc/nginx/basic-auth/<host>.htpasswd` (or `/etc/nginx/basic-auth/<host>/<base>.htpasswd` for a specific base path). When present, `run-nginx` wires it up automatically. The realm is the host name and can be overridden with the environment variable `BASIC_AUTH_REALM`. The realm may contain letters, digits, spaces and `._:/-@(),`; any other character could end the directive, so such a realm is ignored with a warning in the container log and the host name is used.

Without a mounted file, the environment variable `BASIC_AUTH` holds one entry per line, `<host>[/<base>] <user>:<password hash>`, in the format of a htpasswd line; several lines with the same host give several users. `BASIC_AUTH_FILE` names a file with the same content, such as a docker secret, and its entries are added to those of `BASIC_AUTH`. An entry for a base path wins over the entry of its host; for the same host and base a mounted htpasswd file wins over the entries. Create the hash with `htpasswd -nB <user>`, and write every `$` of the hash as `$$` in a compose file:

```yaml
environment:
  BASIC_AUTH: |-
    example.com        alice:$$2y$$05$$...
    example.com/admin  bob:$$2y$$05$$...
```

An entry whose host has other characters than letters, digits and `._:/-`, contains `..`, or whose second word is not `<user>:<hash>` is ignored with a warning in the container log that names the host and never the hash.

Basic authentication protects only over HTTPS. Until the certificate exists (or with `SSL=off`) the host is served over plain HTTP and credentials would travel unencrypted, so protect a host once it is served over HTTPS.

### OIDC authentication

A forwarded host can require a sign-in at an OpenID Connect identity provider such as Authentik. This is meant for software that cannot speak OIDC itself: nginx asks an [oauth2-proxy](https://oauth2-proxy.github.io/oauth2-proxy/) beside the reverse proxy with `auth_request` on every request. A visitor without a session goes to the identity provider and comes back to the page he asked for. The backend then receives the signed-in user in the request headers `X-Auth-Request-User`, `X-Auth-Request-Email` and `X-Auth-Request-Groups`.

The environment variable `OIDC_AUTH` holds one entry per line, `<host>[/<base>] <oauth2-proxy> [<groups>]`:

```yaml
environment:
  OIDC_AUTH: |-
    code.example.com        oauth2-proxy:4180
    code.example.com/admin  oauth2-proxy:4180 admins,operators
```

- `<host>[/<base>]` names the host and optional base path as in `BASIC_AUTH`. An entry for a base path wins over the entry of its host.
- `<oauth2-proxy>` is the address of the oauth2-proxy, `host:port`, optionally with `http://` or `https://`, default `http://`. All entries of one host name the same oauth2-proxy, because `/oauth2/` of the host and its session cookie belong to one; an entry with another oauth2-proxy for a host that already has one is ignored with a warning.
- `<groups>` is optional, a comma separated list of letters, digits and `._:-`. Only members of one of these groups pass; every other signed-in user gets 403 with the no-access page of `mwaeckerlin/nginx`, in English or German. Without it every user that the identity provider signs in for the client passes: in Authentik every user of the instance, unless a policy or a group is bound to the application, or `OAUTH2_PROXY_ALLOWED_GROUPS` of the oauth2-proxy limits it.
- `<host>/<base> off` exempts a base path from the entry of its host: the path is forwarded without a sign-in, such as a webhook that brings its own token. The user headers and the oauth2-proxy cookies of the client are removed there.

```yaml
environment:
  FORWARD: |-
    opencode.example.com        opencode-sandbox:4096
    opencode.example.com/alert  opencode-sandbox:4096
  OIDC_AUTH: |-
    opencode.example.com        oauth2-proxy:4180
    opencode.example.com/alert  off
```

An entry that no `FORWARD` rule reaches, such as `example.com/app` without a forward for `example.com/app`, protects nothing; it is logged with a warning that names the entry.

On a host where an entry protects a location, every path below `/oauth2/` goes to the oauth2-proxy: `/oauth2/start` begins the sign-in, `/oauth2/callback` receives the answer of the identity provider, `/oauth2/sign_out` ends the session. A `FORWARD` or `REDIRECT` rule for `<host>/oauth2` or a path below it, on a host with an entry, is ignored with a warning, because it would take the sign-in away from the oauth2-proxy. After the sign-in the oauth2-proxy sends the visitor back to the page he asked for, and to no other site: an `rd` that names a host outside `OAUTH2_PROXY_WHITELIST_DOMAINS`, or a path such as `//evil.example/`, ends on `/` of the host. `/oauth2/sign_out?rd=<URL>` sends the visitor on to `<URL>`, such as the end-session URL of the identity provider; the host of `<URL>` must be listed in `OAUTH2_PROXY_WHITELIST_DOMAINS`. WebSockets keep working, because the browser sends the session cookie with the upgrade request.

A backend reads the user from exactly three headers: `X-Auth-Request-User`, `X-Auth-Request-Email` and `X-Auth-Request-Groups`. On a location that an entry protects they always come from the oauth2-proxy. The proxy removes every client copy of these and of the other headers a backend could take the user from: `X-Auth-Request-Preferred-Username`, `X-Auth-Request-Access-Token`, `X-Auth-Request-Redirect`, `X-Forwarded-User`, `X-Forwarded-Email`, `X-Forwarded-Groups`, `X-Forwarded-Preferred-Username`, `X-Forwarded-Access-Token` and `Remote-User`; nginx drops a header with an underscore in its name, such as `X_Auth_Request_User`, anyway. They are removed on every location of a host with an entry, exempted paths included, whatever `OIDC_AUTH_STRIP_HEADERS` says. `OIDC_AUTH_STRIP_HEADERS` decides about the hosts without an entry: with the default `on` the proxy removes these headers there too, so no backend can be given a forged user; `off` passes the client's headers there, for a reverse proxy behind another one that signs the users in. Without a valid `OIDC_AUTH` entry the proxy passes these headers as before.

The session cookie of the oauth2-proxy is valid on every host that oauth2-proxy serves. So, as soon as `OIDC_AUTH` holds a valid entry, the proxy removes from the Cookie header of every forwarded request, on every host, each cookie whose name starts with `OIDC_AUTH_COOKIE_NAME`, default `_oauth2_proxy`, the prefix of the session, its parts and the CSRF cookie; set it to the `OAUTH2_PROXY_COOKIE_NAME` of the oauth2-proxy when that differs. It removes up to four such cookies one by one and passes every other cookie unchanged. When a fifth one is left, the request reaches the backend without any Cookie header. A name with other characters than letters, digits, `_` and `-` is replaced by the default with a warning.

A location that basic authentication protects ignores its `OIDC_AUTH` entry with a warning that names the host, and keeps its basic authentication; remove one of the two. An entry whose host has other characters than letters, digits and `._:/-` or contains `..`, whose oauth2-proxy is no `host:port` with a port from 1 to 65535, or whose groups carry other characters, is ignored with a warning that names the host; every other entry stays in effect. When the oauth2-proxy does not answer, a protected location shows the maintenance page with status 502.

The headers are only as trustworthy as the path to the backend: put each backend on a network it shares with the reverse proxy alone, so no other container can send it a user header. The session cookie is marked secure, so serve the host over HTTPS.

#### Authentik and oauth2-proxy

In Authentik, create an OAuth2/OpenID provider of client type *confidential* with the redirect URI `https://<host>/oauth2/callback` for every protected host, the scopes `openid`, `email` and `profile`, and *Subject mode* "Based on the username", so `X-Auth-Request-User` carries the username; with another subject mode it carries what Authentik sends as `sub`. Create an application for the provider; its slug is part of the issuer URL `https://<authentik>/application/o/<slug>/`. The scope `profile` sends the groups of the user. Store the client secret of the provider and a cookie secret of 16, 24 or 32 random characters (`openssl rand -hex 16`) as Docker secrets:

```yaml
services:
  reverse-proxy:
    image: mwaeckerlin/reverse-proxy
    ports:
      - "${BIND_ADDRESS:+${BIND_ADDRESS:-}:}80:8080"
      - "${BIND_ADDRESS:+${BIND_ADDRESS:-}:}443:8443"
    environment:
      FORWARD: |-
        code.example.com code-server:8080
      OIDC_AUTH: |-
        code.example.com oauth2-proxy:4180 developers
    networks:
      - proxy-oauth2
      - proxy-code-server

  oauth2-proxy:
    image: quay.io/oauth2-proxy/oauth2-proxy
    environment:
      OAUTH2_PROXY_PROVIDER: oidc
      OAUTH2_PROXY_OIDC_ISSUER_URL: https://auth.example.com/application/o/reverse-proxy/
      OAUTH2_PROXY_CLIENT_ID: reverse-proxy
      OAUTH2_PROXY_CLIENT_SECRET_FILE: /run/secrets/oidc_client_secret
      OAUTH2_PROXY_COOKIE_SECRET_FILE: /run/secrets/oidc_cookie_secret
      OAUTH2_PROXY_HTTP_ADDRESS: 0.0.0.0:4180
      OAUTH2_PROXY_REVERSE_PROXY: "true"
      OAUTH2_PROXY_SET_XAUTHREQUEST: "true"
      OAUTH2_PROXY_UPSTREAMS: static://202
      OAUTH2_PROXY_EMAIL_DOMAINS: "*"
      OAUTH2_PROXY_SCOPE: openid email profile
      OAUTH2_PROXY_CODE_CHALLENGE_METHOD: S256
      OAUTH2_PROXY_SKIP_PROVIDER_BUTTON: "true"
      OAUTH2_PROXY_SESSION_COOKIE_MINIMAL: "true"
      OAUTH2_PROXY_COOKIE_SAMESITE: lax
      OAUTH2_PROXY_INSECURE_OIDC_ALLOW_UNVERIFIED_EMAIL: "true"
      OAUTH2_PROXY_WHITELIST_DOMAINS: auth.example.com
    secrets:
      - oidc_client_secret
      - oidc_cookie_secret
    networks:
      - proxy-oauth2

  code-server:
    image: example/code-server
    networks:
      - proxy-code-server

secrets:
  oidc_client_secret:
    file: secrets/oidc_client_secret
  oidc_cookie_secret:
    file: secrets/oidc_cookie_secret
networks:
  proxy-oauth2:
  proxy-code-server:
```

The oauth2-proxy must reach the issuer URL, and so must the browser. Without `OAUTH2_PROXY_REDIRECT_URL` it builds the callback from the host of each request, so one oauth2-proxy serves every protected host of the reverse proxy. `OAUTH2_PROXY_UPSTREAMS: static://202` makes it answer the checks of nginx and forward nothing itself, `OAUTH2_PROXY_CODE_CHALLENGE_METHOD: S256` signs in with PKCE, `OAUTH2_PROXY_SESSION_COOKIE_MINIMAL` keeps the tokens out of the session cookie, so the cookie stays small, and `OAUTH2_PROXY_COOKIE_SAMESITE: lax` keeps other sites from sending the session cookie with their requests; the cookie is `HttpOnly` and `Secure` by default.

To end the Authentik session as well, link sign-out to `/oauth2/sign_out?rd=https://auth.example.com/application/o/reverse-proxy/end-session/`.

### PROXY protocol

Behind a load balancer that forwards TCP, such as HAProxy in front of a Docker Swarm, the proxy sees the address of the load balancer instead of the client. With `PROXY_PROTOCOL=yes` it listens on two more ports, which take the client address from the PROXY protocol header, version 1 or 2, that the load balancer sends at the start of each connection:

| Port | After the PROXY header | Without PROXY header |
| --- | --- | --- |
| `18080` | HTTP, as on `8080` | connection closed |
| `18443` | HTTPS, as on `8443` | connection closed |

Each of them serves the same hosts, rules and pages as its port; `18443` serves a host as soon as `8443` does, once its certificate exists. `8080` and `8443` stay as they are, for containers that connect directly, and answer a PROXY header with 400. With the default `PROXY_PROTOCOL=no` neither `18080` nor `18443` is open. Another value than `yes` or `no` is replaced by `no` with a warning in the container log.

`PROXY_TRUSTED_NETWORKS` lists the addresses or networks of the load balancers, IPv4 or IPv6, separated by commas or spaces, default `10.0.0.0/8,172.16.0.0/12,192.168.0.0/16`: the private networks of RFC 1918, which hold the bridge and overlay networks Docker creates by default. For a connection from one of them, the client address of the header replaces the address of the connection in the access log and in `X-Real-IP` and `X-Forwarded-For` to the backend. A connection from any other address keeps its own address. A value without entries takes the default. An entry that is no address stops the container before nginx starts, with `invalid PROXY_TRUSTED_NETWORKS entry '<entry>'` in the container log, also while `PROXY_PROTOCOL` is `no`.

```yaml
environment:
  PROXY_PROTOCOL: "yes"
  PROXY_TRUSTED_NETWORKS: 10.0.1.0/24
```

HAProxy sends the header with `send-proxy` (version 1) or `send-proxy-v2` on the `server` line of a `mode tcp` backend, such as `server proxy reverse-proxy:18443 send-proxy-v2`.

### Proxy in front with X-Forwarded-For

Behind an HTTP proxy, such as another reverse proxy or a CDN, every request comes from the address of that proxy. `FORWARDED_TRUSTED_NETWORKS`, the setting of [mwaeckerlin/nginx](https://github.com/mwaeckerlin/nginx), lists the addresses or networks of those proxies, IPv4 or IPv6, separated by commas or spaces, empty by default:

```yaml
environment:
  FORWARDED_TRUSTED_NETWORKS: 10.0.2.0/24
```

A request on `8080` or `8443` from one of them gets the last address of its `X-Forwarded-For` header that lies in no listed network, or the first address when all of them lie in listed networks. That address stands in the access log and reaches the backend in `X-Real-IP` and as the first address of `X-Forwarded-For`. A request from any other address keeps its own address. With the empty default the proxy ignores the header and passes it on to the backend with the address of the connection appended. `18080` and `18443` trust only `PROXY_TRUSTED_NETWORKS`. An entry that is no address stops the container before nginx starts, with `invalid FORWARDED_TRUSTED_NETWORKS entry '<entry>'` in the container log.

### Other environment variables

- `PROXY_PROTOCOL`: `yes` opens `18080` and `18443` for connections with a PROXY protocol header, default `no`; see [PROXY protocol](#proxy-protocol).
- `PROXY_TRUSTED_NETWORKS`: comma separated addresses or networks whose PROXY header sets the client address, default `10.0.0.0/8,172.16.0.0/12,192.168.0.0/16`; see [PROXY protocol](#proxy-protocol).
- `FORWARDED_TRUSTED_NETWORKS`: comma separated addresses or networks whose `X-Forwarded-For` header sets the client address on `8080` and `8443`, default empty; see [Proxy in front with X-Forwarded-For](#proxy-in-front-with-x-forwarded-for).
- `PROXY_REDIRECT_OFF`: whitespace separated list of `host[/base]` for which nginx `proxy_redirect` is turned off. By default, a redirect of the backend to its internal address (`Location: http://backend:8080/x/`) is rewritten to the public host (`http://<host>:8080/x/`); for the listed entries the header passes unchanged.
- `CLIENT_MAX_BODY_SIZE`: largest request body, default `0` for no limit; a larger body answers 413.
- `CLIENT_BODY_BUFFER_SIZE`: memory buffer for a request body before nginx writes it to a temporary file, default `128k`.
- `PROXY_BUFFERS`: number and size of the buffers for a backend response, as nginx `proxy_buffers`, default `32 4k`.
- `PROXY_CONNECT_TIMEOUT`: time to connect to a backend, default `1200` seconds.
- `PROXY_READ_TIMEOUT`: time a backend may stay silent while answering, default `86400` seconds; a backend that takes longer gets the 504 page.
- `PROXY_SEND_TIMEOUT`: time a backend may take to read the forwarded request, default `1200` seconds.
- `SEND_TIMEOUT`: time a client may take to read the response, default `1200` seconds.
- `WORKER_CONNECTIONS`: connections per nginx worker, default `1024`.
- `KEEPALIVE_TIMEOUT`: how long an idle client connection stays open, default `65` seconds.
- `HSTS_MAX_AGE`: lifetime of `Strict-Transport-Security` in seconds, default `31536000` (one year); `0` tells browsers to forget the HSTS of the host.
- `X_ROBOTS_TAG`: value of the header `X-Robots-Tag` on the answer to an unconfigured host, default `noindex, nofollow`; letters, digits, spaces and `,:._+/-`, and an empty value leaves the header out. A forwarded host gets the header of its backend.

Times are seconds, or carry an nginx unit (`ms`, `s`, `m`, `h`, `d`, `w`, `M`, `y`); sizes are bytes, or carry `k`, `m` or `g`. An empty variable takes the default, except `X_ROBOTS_TAG`; a value of another form is replaced by the default with a warning in the container log, so it can neither stop the proxy nor add a directive to its configuration.

### Security trade-offs

- **No request size limit** (`CLIENT_MAX_BODY_SIZE=0`): uploads of any size reach the backend, as cloud applications need it; a client can fill the temporary space of the proxy. Set a limit where no backend takes large uploads.
- **Long timeouts** (`PROXY_READ_TIMEOUT=86400`, `PROXY_CONNECT_TIMEOUT`, `PROXY_SEND_TIMEOUT` and `SEND_TIMEOUT` `1200`): long running requests and WebSockets stay open for a day; slow clients and backends hold connections that long. Lower them where no backend needs it.
- **User headers from the client** (`OIDC_AUTH_STRIP_HEADERS=off`, or no valid `OIDC_AUTH` entry): on locations without OIDC a client can send any `X-Auth-Request-User`, and a backend that trusts it accepts a forged user. Keep the default `on` unless another proxy in front signs the users in and sets these headers.
- **Unchecked certificate of the oauth2-proxy** (`https://` in an `OIDC_AUTH` entry): the proxy does not verify the certificate of the oauth2-proxy, as for backends. Keep the oauth2-proxy on a network that only the proxy shares.
- **Trusted networks for the PROXY header** (`PROXY_TRUSTED_NETWORKS`, default every private network of RFC 1918): every container in such a network that reaches `18080` or `18443` can send any client address, which then stands in the access log and reaches the backends in `X-Real-IP` and `X-Forwarded-For`. Name only the network or the addresses of the load balancers, and let no one but the load balancer reach `18080` and `18443`.
- **Trusted networks for X-Forwarded-For** (`FORWARDED_TRUSTED_NETWORKS`, empty by default): every client in a listed network can send any client address in `X-Forwarded-For`. List only the proxies in front.
- **Unverified email** (`OAUTH2_PROXY_INSECURE_OIDC_ALLOW_UNVERIFIED_EMAIL=true` in the example): Authentik sends `email_verified` false, and without this setting the oauth2-proxy refuses every user. `X-Auth-Request-Email` then carries an address nobody confirmed; let a backend decide by `X-Auth-Request-User` and `X-Auth-Request-Groups`, never by the email.

### Security headers

The proxy is authoritative for two response headers on forwarded requests: `Referrer-Policy: no-referrer` and `X-Content-Type-Options: nosniff` are set exactly once, replacing any backend copy. HTTPS responses carry `Strict-Transport-Security` with the lifetime `HSTS_MAX_AGE`, one year by default.

## Ports

The reverse proxy listens on port `8080` for HTTP and `8443` for HTTPS; with `PROXY_PROTOCOL=yes` also on `18080` and `18443`, for a load balancer that sends a PROXY protocol header, see [PROXY protocol](#proxy-protocol). Map them to the public ports in your compose file, e.g. `80:8080` and `443:8443`. The compose file of this repository and the examples below publish them on every address of the host, IPv4 and IPv6, as long as `BIND_ADDRESS` is unset or empty. `BIND_ADDRESS` limits them to one address of the host: `127.0.0.1` serves the local machine alone, an IPv6 address stands in brackets, such as `[::1]`. `0.0.0.0` publishes on every IPv4 address and on no IPv6 address.

## Migration from the previous versions

- The old versions passed rules **on the command line / in a file** with a `--` prefix (`--forward …`, `--redirect …`). The prefix is **gone**: in the file, write `forward …` / `redirect …` without `--`.
- The intermediate version configured the rules as **build arguments** and baked them into the image. Configuration is now done again **at runtime** via the `FORWARD`/`REDIRECT` environment variables and/or the `/config/reverse-proxy.conf` file — no image rebuild is needed to change the routing.
- The container now boots via its default command; a `command: /start.sh` override from an old deployment must be removed.
- Ports are `8080`/`8443` inside the container — map `80:8080` and `443:8443`.

## Example

A minimal HTTP-only stack (SSL omitted for simplicity):

```yaml
services:
  reverse-proxy:
    image: mwaeckerlin/reverse-proxy
    ports:
      - "${BIND_ADDRESS:+${BIND_ADDRESS:-}:}8080:8080"
    environment:
      FORWARD: |-
        localhost   localserver:8080
        demo        demo:8080
        doesnotrun  doesnotrun:8080
      REDIRECT: |-
        extern      example.com

  localserver:
    image: mwaeckerlin/nginx
  demo:
    image: mwaeckerlin/nginx
  # not a web server -> the maintenance page is shown for `doesnotrun`
  doesnotrun:
    image: mwaeckerlin/very-base
    command: ["sleep", "infinity"]
```

Requests to `localhost` and `demo` are forwarded to the respective backends, `extern` is permanently redirected to `example.com`, and `doesnotrun` shows the maintenance page.

## SSL with Let's Encrypt

[mwaeckerlin/reverse-proxy](https://github.com/mwaeckerlin/reverse-proxy) and [mwaeckerlin/letsencrypt](https://github.com/mwaeckerlin/letsencrypt) share the volumes for the `/acme` challenge and the certificates in `/etc/letsencrypt`. When a certificate appears or is renewed under `/etc/letsencrypt/live`, the reverse proxy reloads and serves it. Restart [mwaeckerlin/letsencrypt](https://github.com/mwaeckerlin/letsencrypt) at most once per hour, because too many failed attempts block the account.

### DH parameters

The Diffie-Hellman parameters are generated at the first container start (not baked into the image) with `DHPARAM` bits (default `4096`) and kept on `DHPARAM_FILE` (default `/etc/letsencrypt/dhparam.pem`), so they are generated only once. The first start therefore takes a while; provide a ready-made file at `DHPARAM_FILE` (or a smaller `DHPARAM`) to skip or speed up generation.

Because Let's Encrypt must write into `/etc/letsencrypt` and `/acme`, but volumes created by `docker compose` cannot be assigned an owner, the service `fix-permission` starts up once and assigns the paths to `${RUN_USER}` by running `${ALLOW_USER}` (defined as `chown -R ${RUN_USER}:${RUN_GROUP}` in [mwaeckerlin/scratch](https://github.com/mwaeckerlin/scratch)).

```yaml
services:
  fix-permission:
    image: mwaeckerlin/very-base
    command:
      - '/bin/sh'
      - '-c'
      - '$${ALLOW_USER} /etc/letsencrypt /acme'
    volumes:
      - type: volume
        source: certificates
        target: /etc/letsencrypt
      - type: volume
        source: acme
        target: /acme

  reverse-proxy:
    image: mwaeckerlin/reverse-proxy
    depends_on:
      - fix-permission
    ports:
      - "${BIND_ADDRESS:+${BIND_ADDRESS:-}:}80:8080"
      - "${BIND_ADDRESS:+${BIND_ADDRESS:-}:}443:8443"
    environment:
      FORWARD: |-
        example-service.example.com example-service:4000
    networks:
      - proxy-letsencrypt
      - proxy-example-service
    volumes:
      - type: volume
        source: certificates
        target: /etc/letsencrypt
      - type: volume
        source: acme
        target: /acme

  letsencrypt:
    image: mwaeckerlin/letsencrypt
    depends_on:
      - fix-permission
      - reverse-proxy
    environment:
      EMAIL: 'marc@example.com'
      DOMAINS: 'example-service.example.com'
      PREFIXES: ''
    networks:
      - proxy-letsencrypt
    volumes:
      - type: volume
        source: certificates
        target: /etc/letsencrypt
      - type: volume
        source: acme
        target: /acme
    deploy:
      restart_policy:
        condition: on-failure
        delay: 1h

  example-service:
    image: example-service
    networks:
      - proxy-example-service

volumes:
  certificates: {}
  acme: {}
networks:
  proxy-letsencrypt:
  proxy-example-service:
```

## Tests

The image ships an end-to-end test suite driven by pytest against a real `docker compose` stack (`tests/e2e/`), an HTTPS suite with a local ACME server (`tests/e2e-https/`), an OIDC suite in which Playwright signs in through a real Authentik in Chromium and Firefox (`tests/e2e-oidc/`, every secret generated for the run), a headless-image contract check (`tests/image-contract.sh`), the check that every published port lies on every address of the host unless `BIND_ADDRESS` names one (`tests/compose-contract.sh`), the check of the configuration rendered from the environment (`tests/config-contract.sh`) and the check of the feature register ([FEATURES.md](FEATURES.md), [TESTS.md](TESTS.md)); fixed defects stand in [BUGS.md](BUGS.md). Before every run the OIDC suite reads the newest Authentik release from `api.github.com` and builds the Authentik image of that release from `ghcr.io`; a token in `GITHUB_TOKEN` or `GH_TOKEN` raises the rate limit of the GitHub API. The image is built and published for `linux/amd64` and `linux/arm64` by the reusable workflow of [mwaeckerlin/scratch](https://github.com/mwaeckerlin/scratch#publishing-on-docker-hub). Run everything with:

```bash
npm test
```

The building blocks, the runs and the deployment are described in [ARCHITECTURE.md](ARCHITECTURE.md).
