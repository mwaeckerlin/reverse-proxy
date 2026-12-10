/**

  run-nginx -- headless supervisor and configuration generator for the
  reverse-proxy image. There is no shell in the container, so everything the old
  start.sh / nginx-configure.sh did in shell is done here in C++:

    1. Render /etc/nginx from the /etc/nginx.template with environment variable
       substitution (the envwrap mechanism), so nginx can be configured at
       instantiation time -- something nginx cannot do on its own.
    2. Generate the per-virtual-host server blocks from the forward / redirect
       rules, taken from the environment variables FORWARD and REDIRECT and/or
       from the file /config/reverse-proxy.conf. Wire per-domain basic-auth
       and the OIDC forward-auth through an oauth2-proxy.
    3. Start nginx and keep it running.
    4. Watch the certificates in /etc/letsencrypt/live and the configuration in
       /config; on any change, regenerate and reload nginx gracefully.
    5. Forward termination signals to nginx for a clean shutdown (PID 1 duty).

  Configuration format (the `--` prefix of the old parameter form is dropped):

    FORWARD / REDIRECT environment variables, one rule per line:
        <source> <target>

    /config/reverse-proxy.conf, one rule per line, verb as first word:
        forward   <source> <target>
        redirect  <source> <target>

  Environment and file are merged; on a conflict (same source) the file wins.

 */

#include <arpa/inet.h>
#include <sys/inotify.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#include <signal.h>
#include <algorithm>
#include <cctype>
#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <sstream>
#include <string>
#include <unordered_map>
#include <vector>

using namespace std;
namespace fs = std::filesystem;

extern char **environ;

static const char *TEMPLATE_DIR = "/etc/nginx.template";
static const char *TARGET_DIR = "/etc/nginx";
static const char *SERVER_DIR = "/etc/nginx/server.d";
static const char *BASIC_AUTH_DIR = "/etc/nginx/basic-auth";
static const char *BASIC_AUTH_ENV_DIR = "/etc/nginx/basic-auth-env";
static const char *CONFIG_FILE = "/config/reverse-proxy.conf";
static const char *WATCH_CERTS = "/etc/letsencrypt/live";
static const char *WATCH_CONFIG = "/config";

static pid_t nginxPid = 0;

// --------------------------------------------------------------- helpers ---

static string env(const string &key, const string &def = "") {
  const char *v = getenv(key.c_str());
  return v ? string(v) : def;
}

// Split on any whitespace, dropping empty tokens.
static vector<string> tokens(const string &s) {
  vector<string> out;
  istringstream in(s);
  string t;
  while (in >> t)
    out.push_back(t);
  return out;
}

// ------------------------------------------------------------- settings ---
// Values rendered into the template as ${NAME}, OIDC_AUTH_COOKIE_NAME among them
// (conf.d/oidc.conf), and OIDC_AUTH_STRIP_HEADERS and PROXY_PROTOCOL, which run-nginx reads itself. The first four belong to the template of
// mwaeckerlin/nginx, whose environment the final stage does not inherit. An
// invalid value is replaced by the default with a warning, so it can neither
// break the configuration nor inject a directive.

// Header: the characters mwaeckerlin/nginx allows for X_ROBOTS_TAG in envwrap,
// and the empty value, for which nginx sends no header. Name: a cookie name of
// letters, digits, `_` and `-`, which stands in a regular expression as it is.
enum class Kind { Number, Size, Time, Buffers, Header, Switch, YesNo, Name };

struct Setting {
  const char *name;
  const char *def;
  Kind kind;
};

static const Setting SETTINGS[] = {
    {"WORKER_CONNECTIONS", "1024", Kind::Number},
    {"KEEPALIVE_TIMEOUT", "65", Kind::Time},
    {"CLIENT_MAX_BODY_SIZE", "0", Kind::Size},
    {"X_ROBOTS_TAG", "noindex, nofollow", Kind::Header},
    {"CLIENT_BODY_BUFFER_SIZE", "128k", Kind::Size},
    {"PROXY_BUFFERS", "32 4k", Kind::Buffers},
    {"PROXY_CONNECT_TIMEOUT", "1200", Kind::Time},
    {"PROXY_READ_TIMEOUT", "86400", Kind::Time},
    {"PROXY_SEND_TIMEOUT", "1200", Kind::Time},
    {"SEND_TIMEOUT", "1200", Kind::Time},
    {"HSTS_MAX_AGE", "31536000", Kind::Number},
    {"OIDC_AUTH_STRIP_HEADERS", "on", Kind::Switch},
    {"OIDC_AUTH_COOKIE_NAME", "_oauth2_proxy", Kind::Name},
    {"PROXY_PROTOCOL", "no", Kind::YesNo},
};

// Length of the leading run of digits.
static size_t digits(const string &s, size_t from = 0) {
  size_t i = from;
  while (i < s.size() && isdigit(static_cast<unsigned char>(s[i])))
    ++i;
  return i - from;
}

static bool validSize(const string &s) {
  size_t n = digits(s);
  if (n == 0)
    return false;
  return n == s.size() || (n + 1 == s.size() && string("kKmMgG").find(s[n]) != string::npos);
}

static bool validValue(const string &s, Kind kind) {
  size_t n = digits(s);
  switch (kind) {
  case Kind::Number:
    return n > 0 && n == s.size();
  case Kind::Size:
    return validSize(s);
  case Kind::Time: {
    if (n == 0)
      return false;
    const string unit = s.substr(n);
    for (const char *u : {"", "ms", "s", "m", "h", "d", "w", "M", "y"})
      if (unit == u)
        return true;
    return false;
  }
  case Kind::Buffers:
    return n > 0 && n + 1 < s.size() && s[n] == ' ' && validSize(s.substr(n + 1));
  case Kind::Header:
    return s.find_first_not_of("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
                               "0123456789 ,:._+/-") == string::npos;
  case Kind::Switch:
    return s == "on" || s == "off";
  case Kind::YesNo:
    return s == "yes" || s == "no";
  case Kind::Name:
    return s.find_first_not_of("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
                               "0123456789_-") == string::npos;
  }
  return false;
}

static void applySettings() {
  for (const auto &setting : SETTINGS) {
    const char *value = getenv(setting.name);
    if (value && (*value || setting.kind == Kind::Header) && validValue(value, setting.kind))
      continue;
    if (value && *value)
      cerr << "**** WARNING: ignoring invalid " << setting.name << "=" << value
           << ", using " << setting.def << endl;
    setenv(setting.name, setting.def, 1);
  }
}

// ------------------------------------------------ template substitution ---
// Same behaviour as envwrap: substitute ${VAR} from the environment in every
// file below the template and write the result into the target, replacing the
// target's previous content. Runs shell-free so it works in the scratch image.

static string substitute(const string &input) {
  string out = input;
  for (char **p = environ; *p; ++p) {
    string line(*p);
    auto eq = line.find('=');
    if (eq == string::npos)
      continue;
    const string needle = "${" + line.substr(0, eq) + "}";
    const string value = line.substr(eq + 1);
    size_t pos = 0;
    while ((pos = out.find(needle, pos)) != string::npos) {
      out.replace(pos, needle.size(), value);
      pos += value.size();
    }
  }
  return out;
}

static void renderTemplate() {
  if (!fs::exists(TEMPLATE_DIR))
    throw runtime_error(string("template not found: ") + TEMPLATE_DIR);
  // Overwrite in place rather than wiping the target: mounted data such as
  // /etc/nginx/basic-auth lives under the target and must not be removed. Stale
  // generated server blocks are cleared in generateServers().
  fs::create_directories(TARGET_DIR);

  for (const auto &entry : fs::recursive_directory_iterator(TEMPLATE_DIR)) {
    const auto rel = fs::relative(entry.path(), TEMPLATE_DIR);
    const fs::path dst = fs::path(TARGET_DIR) / rel;
    if (entry.is_directory()) {
      fs::create_directories(dst);
      continue;
    }
    fs::create_directories(dst.parent_path());
    ifstream in(entry.path(), ios::binary);
    string content((istreambuf_iterator<char>(in)),
                   istreambuf_iterator<char>());
    ofstream out(dst, ios::binary);
    out << substitute(content);
  }
}

// ------------------------------------------------------ configuration ------

struct Rule {
  bool forward; // true = forward, false = redirect
  string source;
  string target;
};

// Rule tokens are rendered verbatim into the generated nginx configuration:
// restrict them to a safe character set so a malformed or hostile token can
// neither break the configuration nor inject directives — one bad rule must
// never take all virtual hosts down.
static bool safeToken(const string &s) {
  if (s.empty() || s.front() == '/')
    return false;
  for (unsigned char c : s)
    if (!isalnum(c) && c != '.' && c != '_' && c != ':' && c != '/' && c != '-')
      return false;
  return true;
}

// Append a rule after validation; invalid rules are skipped with a warning.
static void addRule(bool forward, const string &source, const string &target,
                    vector<Rule> &out) {
  if (!safeToken(source) || !safeToken(target)) {
    cerr << "**** WARNING: ignoring invalid rule: " << source << ' ' << target
         << endl;
    return;
  }
  out.push_back({forward, source, target});
}

// Parse "<source> <target>" from a single line; ignores blank / comment lines.
static bool parsePair(const string &line, string &source, string &target) {
  string trimmed = line;
  auto hash = trimmed.find('#');
  if (hash != string::npos)
    trimmed = trimmed.substr(0, hash);
  auto t = tokens(trimmed);
  if (t.size() < 2)
    return false;
  source = t[0];
  target = t[1];
  return true;
}

static void appendRules(const string &block, bool forward, vector<Rule> &out) {
  istringstream in(block);
  string line;
  while (getline(in, line)) {
    string source, target;
    if (parsePair(line, source, target))
      addRule(forward, source, target, out);
  }
}

// Environment FORWARD / REDIRECT plus the file, merged. File wins on conflict
// (same source), so the file's rules replace any environment rule sharing the
// source. Environment rules are read first, then filtered, then the file rules
// are appended.
static vector<Rule> collectRules() {
  vector<Rule> envRules;
  appendRules(env("FORWARD"), true, envRules);
  appendRules(env("REDIRECT"), false, envRules);

  vector<Rule> fileRules;
  if (fs::exists(CONFIG_FILE)) {
    ifstream in(CONFIG_FILE);
    string line;
    while (getline(in, line)) {
      auto t = tokens(line.substr(0, line.find('#')));
      if (t.size() < 3)
        continue;
      if (t[0] == "forward")
        addRule(true, t[1], t[2], fileRules);
      else if (t[0] == "redirect")
        addRule(false, t[1], t[2], fileRules);
    }
  }

  vector<Rule> rules;
  for (const auto &e : envRules) {
    bool overridden = false;
    for (const auto &f : fileRules)
      if (f.source == e.source) {
        overridden = true;
        break;
      }
    if (!overridden)
      rules.push_back(e);
  }
  for (const auto &f : fileRules)
    rules.push_back(f);
  return rules;
}

// ---------------------------------------------------- client address ---
// PROXY_PROTOCOL=yes gives every server block on 8080 and 8443 a twin on the
// port 10000 higher, which accepts only connections that open with a PROXY
// header v1 or v2. When such a connection comes from a network of
// PROXY_TRUSTED_NETWORKS, the client address of the header replaces the
// address of the connection, in the log and in X-Real-IP and X-Forwarded-For.
// nginx sets the source of the client address per server block, never per
// listener, so the PROXY ports have server blocks of their own.
//
// FORWARDED_TRUSTED_NETWORKS, the setting of mwaeckerlin/nginx, does the same
// on 8080 and 8443 with the X-Forwarded-For header of a proxy in front. Its
// lines stand at http level; the PROXY server blocks replace them with their
// own, because the two lists trust different senders.

static const int PROXY_PORT_OFFSET = 10000;
static const char *PROXY_DEFAULT_FILE = "/etc/nginx/conf.d/proxy-protocol.conf";
static const char *FORWARDED_FILE = "/etc/nginx/conf.d/forwarded.conf";
static const char *DEFAULT_TRUSTED_NETWORKS = "10.0.0.0/8,172.16.0.0/12,192.168.0.0/16";

static bool proxyProtocol() { return env("PROXY_PROTOCOL") == "yes"; }

// the set_real_ip_from and real_ip_header lines of the PROXY server blocks
static string g_proxyRealip;

// The listen directive of a server block on a port, and for its PROXY twin the
// PROXY port with the lines that take the client address from the header;
// options such as " ssl" apply to both.
static string listener(int port, bool proxy, const string &options = "") {
  if (!proxy)
    return "  listen " + to_string(port) + options + ";\n";
  return "  listen " + to_string(port + PROXY_PORT_OFFSET) + options + " proxy_protocol;\n" +
         g_proxyRealip;
}

// An IPv4 or IPv6 address with an optional prefix length.
static bool validNetwork(const string &network) {
  const auto slash = network.find('/');
  const string address = network.substr(0, slash);
  unsigned char parsed[sizeof(in6_addr)];
  size_t bits;
  if (inet_pton(AF_INET, address.c_str(), parsed) == 1)
    bits = 32;
  else if (inet_pton(AF_INET6, address.c_str(), parsed) == 1)
    bits = 128;
  else
    return false;
  if (slash == string::npos)
    return true;
  const string prefix = network.substr(slash + 1);
  return !prefix.empty() && prefix.size() <= 3 && digits(prefix) == prefix.size() &&
         stoul(prefix) <= bits;
}

// The entries of a list of networks, separated by commas or spaces. An entry
// that is no network stops the start, so a mistyped list can neither trust
// the wrong senders nor add a directive.
static vector<string> networks(const string &name, string value) {
  replace(value.begin(), value.end(), ',', ' ');
  vector<string> out;
  for (const auto &network : tokens(value)) {
    if (!validNetwork(network))
      throw runtime_error("invalid " + name + " entry '" + network +
                          "': it must be an IPv4 or IPv6 address with an optional prefix length");
    out.push_back(network);
  }
  return out;
}

// PROXY_TRUSTED_NETWORKS; a value without entries takes the private networks of
// RFC 1918, so a PROXY server block never stays without its own list and
// inherits the one of FORWARDED_TRUSTED_NETWORKS.
static vector<string> proxyTrustedNetworks() {
  const auto listed = networks("PROXY_TRUSTED_NETWORKS", env("PROXY_TRUSTED_NETWORKS"));
  return listed.empty() ? networks("PROXY_TRUSTED_NETWORKS", DEFAULT_TRUSTED_NETWORKS) : listed;
}

// Both lists are checked before anything is written. With PROXY_PROTOCOL=yes,
// the default server of the PROXY port 18080 answers a host without a rule the
// way the default server of mwaeckerlin/nginx does on 8080.
static void writeClientAddress() {
  const auto forwarded = networks("FORWARDED_TRUSTED_NETWORKS", env("FORWARDED_TRUSTED_NETWORKS"));
  const auto proxy = proxyTrustedNetworks();
  error_code ec;
  fs::remove(FORWARDED_FILE, ec);
  fs::remove(PROXY_DEFAULT_FILE, ec);
  fs::create_directories(fs::path(FORWARDED_FILE).parent_path());
  if (!forwarded.empty()) {
    ofstream out(FORWARDED_FILE);
    for (const auto &network : forwarded)
      out << "set_real_ip_from " << network << ";\n";
    out << "real_ip_header X-Forwarded-For;\n"
           "real_ip_recursive on;\n";
    if (!out.flush())
      throw runtime_error(string("cannot write ") + FORWARDED_FILE);
  }
  g_proxyRealip.clear();
  if (!proxyProtocol())
    return;
  for (const auto &network : proxy)
    g_proxyRealip += "  set_real_ip_from " + network + ";\n";
  g_proxyRealip += "  real_ip_header proxy_protocol;\n";
  const string port = to_string(8080 + PROXY_PORT_OFFSET);
  ofstream out(PROXY_DEFAULT_FILE);
  out << "server {\n"
      << "  listen " << port << " proxy_protocol default_server;\n"
      << "  listen [::]:" << port << " proxy_protocol default_server;\n"
      << g_proxyRealip
      << "  include /etc/nginx/default-server.conf;\n"
      << "}\n";
  if (!out.flush())
    throw runtime_error(string("cannot write ") + PROXY_DEFAULT_FILE);
}

// -------------------------------------------------- server generation ------

// The realm is rendered between quotes into auth_basic: a quote, backslash,
// semicolon or line break would end the directive and could switch the
// protection off, so such a realm is ignored with a warning and the host
// name serves as realm instead.
static string realmFromEnvironment() {
  static const string realm = [] {
    string value = env("BASIC_AUTH_REALM");
    for (unsigned char c : value)
      if (!isalnum(c) && c != ' ' && c != '.' && c != '_' && c != ':' && c != '/' &&
          c != '-' && c != '@' && c != '(' && c != ')' && c != ',') {
        cerr << "**** WARNING: ignoring invalid BASIC_AUTH_REALM, using the host name"
             << endl;
        return string();
      }
    return value;
  }();
  return realm;
}

// The more specific base path wins; at the same level a mounted file wins over
// an entry of BASIC_AUTH.
static string basicAuth(const string &fromurl, const string &frombase) {
  const string realm = realmFromEnvironment();
  const pair<string, string> levels[] = {
      {"/" + fromurl + "/" + frombase + ".htpasswd", fromurl + "/" + frombase},
      {"/" + fromurl + ".htpasswd", fromurl}};
  for (const auto &[file, name] : levels)
    for (const string dir : {BASIC_AUTH_DIR, BASIC_AUTH_ENV_DIR})
      if (fs::exists(dir + file))
        return "    auth_basic \"" + (realm.empty() ? name : realm) + "\";\n"
               "    auth_basic_user_file " + dir + file + ";\n";
  return "";
}

// readOidcFromEnvironment() fills these from OIDC_AUTH, keyed like BASIC_AUTH by
// host and base.
struct OidcEntry {
  string scheme;  // http:// or https://
  string address; // host:port of the oauth2-proxy
  string groups;  // comma separated, empty for every authenticated user
  bool off;       // `<host>/<base> off` exempts the base path from its host's entry
};
static unordered_map<string, OidcEntry> g_oidc;        // "host" or "host/base"
static unordered_map<string, string> g_oidcHostProxy;  // host -> scheme+address
static vector<string> g_oidcUsed;                      // keys a FORWARD rule reached

static bool oidcActive() {
  for (const auto &entry : g_oidc)
    if (!entry.second.off)
      return true;
  return false;
}

// The entry of this location: the one of the base path wins over the one of the
// host, as for basic authentication; an `off` entry exempts the base path. A
// location that basic authentication protects already is refused for OIDC with
// a warning, so the two never ask the same visitor twice and the basic
// authentication stays.
static const OidcEntry *oidcFor(const string &fromurl, const string &frombase,
                                bool basicAuthProtected) {
  auto found = frombase.empty() ? g_oidc.end() : g_oidc.find(fromurl + frombase);
  if (found == g_oidc.end())
    found = g_oidc.find(fromurl);
  if (found == g_oidc.end())
    return nullptr;
  g_oidcUsed.push_back(found->first);
  if (found->second.off)
    return &found->second;
  if (basicAuthProtected) {
    cerr << "**** WARNING: ignoring OIDC_AUTH for " << fromurl << frombase
         << ": basic authentication protects it already, remove one of the two"
         << endl;
    return nullptr;
  }
  return &found->second;
}

// Without a valid OIDC_AUTH entry the configuration stays as it was before OIDC
// existed. OIDC_AUTH_STRIP_HEADERS=off passes the client's user headers only on
// hosts without an entry; an exempted path and every location of a host with
// an entry always remove them.
static bool stripAuthHeaders() {
  return oidcActive() && env("OIDC_AUTH_STRIP_HEADERS") != "off";
}

// The location asks the oauth2-proxy of its host through /oauth2/auth and sends
// the user it answers with to the backend; a client's own copies of these
// headers never pass. Without a session the visitor goes to /oauth2/start and
// from there to the identity provider. error_page in a location replaces the
// pages of the server, so the maintenance pages are repeated here; an
// unreachable oauth2-proxy makes auth_request answer 500, which gets the
// maintenance page as well.
// Headers by which a backend could take the user from the request. The proxy
// removes every client copy; a protected location sets the first three from
// the answer of the oauth2-proxy.
static const char *USER_HEADERS[] = {
    "X-Auth-Request-User",       "X-Auth-Request-Email",
    "X-Auth-Request-Groups",     "X-Auth-Request-Preferred-Username",
    "X-Auth-Request-Access-Token", "X-Auth-Request-Redirect",
    "X-Forwarded-User",          "X-Forwarded-Email",
    "X-Forwarded-Groups",        "X-Forwarded-Preferred-Username",
    "X-Forwarded-Access-Token",  "Remote-User"};

static string userHeaders(bool fromOauth2Proxy) {
  static const char *values[] = {"$oidc_user", "$oidc_email", "$oidc_groups"};
  string out;
  for (size_t i = 0; i < size(USER_HEADERS); ++i)
    out += string("    proxy_set_header ") + USER_HEADERS[i] + " " +
           (fromOauth2Proxy && i < size(values) ? values[i] : "\"\"") + ";\n";
  return out;
}

// The session cookies of the oauth2-proxy are valid on every host it serves, so
// no backend of an OIDC host gets them; $oidc_backend_cookie is the Cookie
// header without them (conf.d/oidc.conf).
static const char *BACKEND_COOKIE = "    proxy_set_header Cookie $oidc_backend_cookie;\n";

static string oidcProtection(const OidcEntry &oidc) {
  return "    auth_request /oauth2/auth;\n"
         "    set $oidc_auth_args \"" +
         (oidc.groups.empty() ? string() : "allowed_groups=" + oidc.groups) +
         "\";\n"
         "    error_page 401 = /oauth2/start;\n"
         "    error_page 403 /403.html;\n"
         "    error_page 500 =502 /502.html;\n"
         "    error_page 502 /502.html;\n"
         "    error_page 504 /504.html;\n"
         "    error_page 404 /404.html;\n"
         "    auth_request_set $oidc_user $upstream_http_x_auth_request_user;\n"
         "    auth_request_set $oidc_email $upstream_http_x_auth_request_email;\n"
         "    auth_request_set $oidc_groups $upstream_http_x_auth_request_groups;\n"
         "    auth_request_set $oidc_cookie $upstream_http_set_cookie;\n"
         "    add_header Set-Cookie $oidc_cookie;\n" +
         userHeaders(true) + BACKEND_COOKIE;
}

// Sign-in, callback and sign-out below /oauth2/ go to the oauth2-proxy of the
// host; /oauth2/auth answers the check of every protected location.
static string oauth2Locations(const string &proxy) {
  const auto sep = proxy.find("://") + 3;
  const string scheme = proxy.substr(0, sep), address = proxy.substr(sep);
  // the oauth2-proxy builds the callback URL from these, port included
  const string common = "    resolver 127.0.0.11:53 valid=30s;\n"
                        "    set $oauth2_proxy " + address + ";\n"
                        "    proxy_set_header Host $http_host;\n"
                        "    proxy_set_header X-Real-IP $remote_addr;\n"
                        "    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;\n"
                        "    proxy_set_header X-Forwarded-Proto $scheme;\n"
                        "    proxy_set_header X-Forwarded-Host $http_host;\n";
  return "  location /oauth2/ {\n" + common +
         "    proxy_set_header X-Auth-Request-Redirect $oidc_redirect;\n"
         // the callback sets the session cookies, more than the default 4k
         "    proxy_buffer_size 16k;\n"
         "    proxy_buffers 4 16k;\n"
         "    proxy_pass " + scheme + "$oauth2_proxy;\n"
         "  }\n"
         "  location = /oauth2/auth {\n"
         "    internal;\n" + common +
         "    proxy_set_header X-Forwarded-Uri $request_uri;\n"
         "    proxy_set_header Content-Length \"\";\n"
         "    proxy_pass_request_body off;\n"
         "    proxy_pass " + scheme + "$oauth2_proxy/oauth2/auth?$oidc_auth_args;\n"
         "  }\n";
}

// True if PROXY_REDIRECT_OFF (whitespace separated list) contains this host+base.
static bool redirectOff(const string &key) {
  for (const auto &t : tokens(env("PROXY_REDIRECT_OFF")))
    if (t == key)
      return true;
  return false;
}

// Port of nginx-configure.sh forward(): proxy <source> to <target>.
static string forwardLocation(const string &fromurl, const string &frombase,
                              const string &target, const string &basic,
                              const OidcEntry *oidc, bool oidcHost) {
  string toscheme = "http://";
  string tgt = target;
  if (tgt.rfind("http://", 0) == 0 || tgt.rfind("https://", 0) == 0) {
    toscheme = tgt.substr(0, tgt.find("://")) + "://";
    tgt = tgt.substr(tgt.find("://") + 3);
  }
  string tobase, toport, tourl = tgt;
  if (auto s = tgt.find('/'); s != string::npos) {
    tobase = tgt.substr(s);
    if (!tobase.empty() && tobase.back() == '/')
      tobase.pop_back();
    tourl = tgt.substr(0, s);
  }
  if (auto c = tourl.find(':'); c != string::npos) {
    toport = ":" + tourl.substr(c + 1);
    tourl = tourl.substr(0, c);
  }
  string fromport = ":$port"; // source port defaults to the listen port

  ostringstream o;
  o << basic;
  if (oidc && !oidc->off)
    o << oidcProtection(*oidc);
  else if (oidc || oidcHost || stripAuthHeaders())
    o << userHeaders(false);
  if ((!oidc || oidc->off) && oidcActive())
    o << BACKEND_COOKIE;
  o << "    include proxy.conf;\n";
  o << "    resolver 127.0.0.11:53 valid=30s;\n";
  o << "    set $tourl " << tourl << ";\n";
  o << "    if ($request_method ~ ^COPY$) {\n";
  o << "      rewrite " << tobase << "/(.*) " << frombase << "/$1 break;\n";
  o << "    }\n";
  o << "    proxy_cookie_domain " << tourl << " " << fromurl << ";\n";
  if (tobase + "/" != frombase + "/")
    o << "    proxy_cookie_path " << tobase << "/ " << frombase << "/;\n";
  o << "    proxy_pass " << toscheme << "$tourl" << toport << tobase << ";\n";
  if (redirectOff(fromurl + frombase))
    o << "    proxy_redirect off;\n";
  else
    o << "    proxy_redirect " << toscheme << "$tourl" << toport << tobase
      << "/ $scheme://" << fromurl << fromport << frombase << "/;\n";
  // Without a location for the base path itself, nginx answers /<base> with a
  // 301 to /<base>/, and a client that posts, such as Alertmanager or Grafana,
  // does not follow it. The exact location serves /<base> with the same
  // directives, so it gets the same backend, protection and header removal;
  // /<base>x still takes another location.
  const string body = o.str();
  string locations;
  if (!frombase.empty())
    locations = "  location = " + frombase + " {\n" + body + "  }\n";
  return locations + "  location " + frombase + "/ {\n" + body + "  }\n";
}

// Port of nginx-configure.sh redirect(): permanently redirect <source> to <target>.
static string redirectRewrite(const string &source, const string &target) {
  string tgt = target;
  if (!tgt.empty() && tgt.back() == '/')
    tgt.pop_back();
  auto slash = source.find('/');
  if (slash != string::npos) {
    string path = source.substr(slash + 1);
    return "  rewrite ^/" + path + "(/.*)?$ $scheme://" + tgt + "$1 permanent;\n";
  }
  return "  rewrite ^/$ $scheme://" + tgt + "/ permanent;\n";
}

// Split a source into virtual host (fromurl) and optional base path (frombase,
// leading slash, no trailing slash). Also strips an optional source port.
static void splitSource(const string &source, string &fromurl, string &frombase) {
  frombase.clear();
  fromurl = source;
  if (auto s = source.find('/'); s != string::npos) {
    frombase = source.substr(s);
    if (!frombase.empty() && frombase.back() == '/')
      frombase.pop_back();
    fromurl = source.substr(0, s);
  }
  if (auto c = fromurl.find(':'); c != string::npos)
    fromurl = fromurl.substr(0, c);
}

// nginx picks the location from the normalised path, the backend gets the path
// as the client sent it; a dot segment, plain or percent encoded, between `/`
// or `\` (which URL parsers read as `/`) and ended by `;` too (servlet
// containers drop path parameters), would let `/session/../alert/` match one
// location's rule and reach another path of the backend, so such a request is
// refused before any location is chosen. \x5c is the backslash, because nginx
// unescapes a doubled one inside a quoted string.
// The error pages of mwaeckerlin/nginx exist in a few languages; a browser
// whose language has none gets the English page. They are UTF-8, and the
// Content-Type says so for clients that read no meta tag, such as curl or a
// monitoring check; the answers of the backends keep their own Content-Type.
static const char *SERVER_COMMON = "  if ($request_uri ~* \"^[^?]*(/|\\x5c|%2f|%5c)(\\.|%2e){1,2}(/|\\x5c|%2f|%5c|;|%3b|\\?|$)\") {\n"
                                 "    return 400;\n"
                                 "  }\n"
                                 "  error_page 502 /502.html;\n"
                                 "  error_page 504 /504.html;\n"
                                 "  error_page 404 /404.html;\n"
                                 "  location ~ ^/(502|504|404|403)\\.html$ {\n"
                                 "    root /etc/nginx/error;\n"
                                 "    charset utf-8;\n"
                                 "    try_files /$lang$uri /en$uri =404;\n"
                                 "  }\n"
                                 "  location ~ ^/(502|504|404)\\.jpg$ {\n"
                                 "    root /etc/nginx/error;\n"
                                 "  }\n";

static string writeHTTP(const string &server, const string &content, bool proxy) {
  ostringstream o;
  o << "server { # redirect www to non-www\n"
    << listener(8080, proxy) << "  server_name www." << server << ";\n"
       "  location /.well-known/acme-challenge/ {\n"
       "      alias /acme/.well-known/acme-challenge/;\n"
       "  }\n"
       "  location / {\n"
       "    resolver 127.0.0.11:53 valid=30s;\n"
       "    return 302 http://" << server << "$request_uri;\n"
       "  }\n"
       "}\n"
       "server {\n"
    << listener(8080, proxy) << "  server_name " << server << ";\n"
       "  set $port 8080;\n"
    << SERVER_COMMON << content
    << "  location /.well-known/acme-challenge/ {\n"
       "      alias /acme/.well-known/acme-challenge/;\n"
       "  }\n"
       "}\n";
  return o.str();
}

static vector<string> g_generated; // server.d files written by the previous run

// HTTPS variant: served when a certificate for the domain exists and SSL is not
// disabled. http (and www) is redirected to https. Falls back to writeHTTP until
// the certificate appears, so a domain works before Let's Encrypt has issued it.
static string writeHTTPS(const string &server, const string &content, bool proxy) {
  const string live = "/etc/letsencrypt/live/" + server;
  ostringstream o;
  o << "server { # redirect http to https\n"
    << listener(8080, proxy) << "  server_name " << server << " www." << server << ";\n"
       "  location /.well-known/acme-challenge/ {\n"
       "      alias /acme/.well-known/acme-challenge/;\n"
       "  }\n"
       "  location / {\n"
       "    resolver 127.0.0.11:53 valid=30s;\n"
       "    return 302 https://" << server << "$request_uri;\n"
       "  }\n"
       "}\n"
       "server {\n"
    << listener(8443, proxy, " ssl") << "  http2 on;\n"
       "  server_name " << server << ";\n"
       "  set $port 8443;\n"
       "  add_header Strict-Transport-Security max-age=" << env("HSTS_MAX_AGE") << " always;\n"
       "  ssl_certificate " << live << "/fullchain.pem;\n"
       "  ssl_certificate_key " << live << "/privkey.pem;\n"
    << SERVER_COMMON << content
    << "  location /.well-known/acme-challenge/ {\n"
       "      alias /acme/.well-known/acme-challenge/;\n"
       "  }\n"
       "}\n";
  return o.str();
}

static bool sslEnabled() { return env("SSL") != "off"; }

static bool hasCertificate(const string &server) {
  return fs::exists("/etc/letsencrypt/live/" + server + "/fullchain.pem") &&
         fs::exists("/etc/letsencrypt/live/" + server + "/privkey.pem");
}

// BASIC_AUTH and the file named by BASIC_AUTH_FILE (a docker secret) hold one
// entry per line, `<host>[/<base>] <user>:<password hash>`; the entries of one
// host and base become one htpasswd file below BASIC_AUTH_ENV_DIR.
static void writeBasicAuthFromEnvironment() {
  error_code ec;
  fs::remove_all(BASIC_AUTH_ENV_DIR, ec);
  string entries = env("BASIC_AUTH");
  const string file = env("BASIC_AUTH_FILE");
  if (!file.empty()) {
    ifstream in(file);
    if (in)
      entries += "\n" + string((istreambuf_iterator<char>(in)), istreambuf_iterator<char>());
    else
      cerr << "**** WARNING: cannot read BASIC_AUTH_FILE " << file << endl;
  }
  istringstream lines(entries);
  string line;
  while (getline(lines, line)) {
    auto t = tokens(line.substr(0, line.find('#')));
    if (t.empty())
      continue;
    const auto colon = t.size() == 2 ? t[1].find(':') : string::npos;
    if (t.size() != 2 || !safeToken(t[0]) || t[0].find("..") != string::npos ||
        colon == 0 || colon == string::npos || colon + 1 == t[1].size()) {
      // the line may carry a password hash, so only the host is named
      cerr << "**** WARNING: ignoring invalid BASIC_AUTH entry for " << t[0] << endl;
      continue;
    }
    string fromurl, frombase;
    splitSource(t[0], fromurl, frombase);
    const fs::path path = fs::path(BASIC_AUTH_ENV_DIR + ("/" + fromurl) +
                                   (frombase.empty() ? "" : "/" + frombase) + ".htpasswd");
    fs::create_directories(path.parent_path());
    ofstream(path, ios::app) << t[1] << "\n";
  }
}

// `host:port` with a port from 1 to 65535.
static bool hostAndPort(const string &address) {
  const auto colon = address.find(':');
  if (colon == 0 || colon == string::npos || address.find('/') != string::npos)
    return false;
  const string port = address.substr(colon + 1);
  return digits(port) == port.size() && port.size() <= 5 && stoul("0" + port) >= 1 &&
         stoul("0" + port) <= 65535;
}

// OIDC_AUTH: `<host>[/<base>] [http[s]://]<oauth2-proxy host:port> [<group>[,<group>...]]`,
// or `<host>/<base> off`. All entries of one host name the same oauth2-proxy,
// because /oauth2/ of the host and its session cookie belong to exactly one.
static void readOidcFromEnvironment() {
  g_oidc.clear();
  g_oidcHostProxy.clear();
  istringstream lines(env("OIDC_AUTH"));
  string line;
  while (getline(lines, line)) {
    auto t = tokens(line.substr(0, line.find('#')));
    if (t.empty())
      continue;
    if (t.size() == 2 && t[1] == "off") {
      string fromurl, frombase;
      splitSource(t[0], fromurl, frombase);
      if (!safeToken(t[0]) || t[0].find("..") != string::npos || frombase.empty()) {
        cerr << "**** WARNING: ignoring invalid OIDC_AUTH entry for " << t[0]
             << ": off exempts a base path, <host>/<base> off" << endl;
        continue;
      }
      g_oidc[fromurl + frombase] = OidcEntry{"", "", "", true};
      continue;
    }
    OidcEntry entry{"http://", t.size() > 1 ? t[1] : "", t.size() > 2 ? t[2] : "", false};
    for (const char *scheme : {"http://", "https://"})
      if (entry.address.rfind(scheme, 0) == 0) {
        entry.scheme = scheme;
        entry.address = entry.address.substr(strlen(scheme));
      }
    if (t.size() < 2 || t.size() > 3 || !safeToken(t[0]) ||
        t[0].find("..") != string::npos || !safeToken(entry.address) ||
        !hostAndPort(entry.address) ||
        entry.groups.find_first_not_of("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
                                       "0123456789._:,-") != string::npos) {
      cerr << "**** WARNING: ignoring invalid OIDC_AUTH entry for " << t[0] << endl;
      continue;
    }
    string fromurl, frombase;
    splitSource(t[0], fromurl, frombase);
    const string proxy = entry.scheme + entry.address;
    const auto [known, added] = g_oidcHostProxy.emplace(fromurl, proxy);
    if (!added && known->second != proxy) {
      cerr << "**** WARNING: ignoring OIDC_AUTH entry for " << t[0] << ": host " << fromurl
           << " already uses the oauth2-proxy " << known->second << endl;
      continue;
    }
    g_oidc[fromurl + frombase] = entry;
  }
}

static void generateServers() {
  fs::create_directories(SERVER_DIR);
  // Remove the server blocks generated last time (e.g. for a domain that has
  // since been removed from the configuration); template files are left alone.
  for (const auto &name : g_generated)
    fs::remove(fs::path(SERVER_DIR) / name);
  g_generated.clear();

  vector<string> order;                    // server names in first-seen order
  unordered_map<string, string> content;   // server name -> accumulated content
  unordered_map<string, bool> oidcUsed;    // server name -> a location uses OIDC
  g_oidcUsed.clear();

  for (const auto &rule : collectRules()) {
    string fromurl, frombase;
    splitSource(rule.source, fromurl, frombase);
    const bool oidcHost = g_oidcHostProxy.count(fromurl) > 0;
    if (oidcHost && (frombase == "/oauth2" || frombase.rfind("/oauth2/", 0) == 0)) {
      cerr << "**** WARNING: ignoring " << (rule.forward ? "FORWARD" : "REDIRECT")
           << " rule for " << fromurl << frombase
           << ": /oauth2/ of a host with OIDC_AUTH belongs to its oauth2-proxy" << endl;
      continue;
    }
    if (content.find(fromurl) == content.end())
      order.push_back(fromurl);
    if (rule.forward) {
      const string basic = basicAuth(fromurl, frombase);
      const OidcEntry *oidc = oidcFor(fromurl, frombase, !basic.empty());
      if (oidc && !oidc->off)
        oidcUsed[fromurl] = true;
      content[fromurl] += forwardLocation(fromurl, frombase, rule.target, basic, oidc, oidcHost);
    } else
      content[fromurl] += redirectRewrite(rule.source, rule.target);
  }
  for (const auto &entry : g_oidc)
    if (find(g_oidcUsed.begin(), g_oidcUsed.end(), entry.first) == g_oidcUsed.end())
      cerr << "**** WARNING: OIDC_AUTH entry for " << entry.first
           << " matches no FORWARD rule and protects nothing" << endl;

  for (const auto &server : order) {
    if (oidcUsed[server])
      content[server] += oauth2Locations(g_oidcHostProxy[server]);
    const string name = server + ".conf";
    ofstream out(fs::path(SERVER_DIR) / name, ios::binary);
    for (const bool proxy : {false, true}) {
      if (proxy && !proxyProtocol())
        break;
      if (sslEnabled() && hasCertificate(server))
        out << writeHTTPS(server, content[server], proxy);
      else
        out << writeHTTP(server, content[server], proxy);
    }
    g_generated.push_back(name);
  }
}

// ---------------------------------------------------------- lifecycle ------

static void runOpenssl(const string &out, const string &bits) {
  pid_t p = fork();
  if (p == -1)
    return;
  if (p == 0) {
    execl("/usr/bin/openssl", "openssl", "dhparam", "-out", out.c_str(),
          bits.c_str(), nullptr);
    _exit(1);
  }
  int status = 0;
  waitpid(p, &status, 0);
}

// Ensure /etc/nginx/dhparam.pem exists -- the base ssl.conf requires it. The DH
// parameters are generated at start (not baked into the image) with DHPARAM bits
// (default 4096) and kept on the persistent DHPARAM_FILE, so they are generated
// only once. A pre-generated file (e.g. mounted) is used as-is.
static void ensureDhparam() {
  const string persistent = env("DHPARAM_FILE", "/etc/letsencrypt/dhparam.pem");
  const string target = string(TARGET_DIR) + "/dhparam.pem";
  const string bits = env("DHPARAM", "4096");
  if (!fs::exists(persistent))
    runOpenssl(persistent, bits); // no-op if the path is not writable
  error_code ec;
  if (fs::exists(persistent))
    fs::copy_file(persistent, target, fs::copy_options::overwrite_existing, ec);
  else if (!fs::exists(target))
    runOpenssl(target, bits);
}

static void rebuild() {
  applySettings();
  renderTemplate();
  writeClientAddress();
  writeBasicAuthFromEnvironment();
  readOidcFromEnvironment();
  ensureDhparam();
  generateServers();
}

static void startNginx() {
  nginxPid = fork();
  if (nginxPid == -1)
    exit(EXIT_FAILURE);
  if (nginxPid != 0)
    return;
  cout << "---- STARTING PROCESS NGINX, PID=" << getpid() << endl;
  execl("/usr/sbin/nginx", "/usr/sbin/nginx", nullptr);
  perror("execl nginx");
  exit(EXIT_FAILURE);
}

// Forward termination to nginx for a graceful shutdown, then leave. As PID 1 the
// kernel applies no default action, so without this handler `docker stop` would
// be ignored until SIGKILL and nginx would die abruptly.
static void onTerminate(int) {
  if (nginxPid > 0)
    kill(nginxPid, SIGQUIT); // graceful stop
  int status = 0;
  if (nginxPid > 0)
    waitpid(nginxPid, &status, 0);
  _exit(0);
}

int main() try {
  signal(SIGTERM, onTerminate);
  signal(SIGINT, onTerminate);

  rebuild();
  startNginx();

  while (true) {
    pid_t watcher = fork();
    if (watcher == -1)
      exit(EXIT_FAILURE);
    if (watcher == 0) {
      cout << "---- WATCHING CERTIFICATES AND CONFIGURATION, PID=" << getpid()
           << endl;
      execl("/usr/bin/inotifywait", "/usr/bin/inotifywait", "-q", "-r", "-e",
            "close_write", "-e", "create", "-e", "moved_to", "-e", "delete",
            WATCH_CERTS, WATCH_CONFIG, nullptr);
      perror("execl inotifywait");
      exit(EXIT_FAILURE);
    }

    int status = 0;
    pid_t done = wait(&status);
    if (done == nginxPid) {
      cerr << "**** ERROR: NGINX TERMINATED, STATUS=" << WEXITSTATUS(status)
           << endl;
      exit(EXIT_FAILURE);
    }
    if (done == watcher) {
      if (WIFEXITED(status) && WEXITSTATUS(status) != 0) {
        cerr << "**** ERROR: WATCHING FAILED, STATUS=" << WEXITSTATUS(status)
             << endl;
        exit(EXIT_FAILURE);
      }
      cout << "**** configuration or certificate changed, reloading" << endl;
      rebuild();
      if (nginxPid > 0)
        kill(nginxPid, SIGHUP); // graceful reload
    }
  }
  return 0;
} catch (const exception &e) {
  cerr << "EXCEPTION: " << e.what() << endl;
  return 1;
}
