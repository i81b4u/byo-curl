#!/bin/sh
# Do not use set -e here: the suite should report every failed check in one run.
set -u

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"

# When run from a checkout, test its local build.  The Docker image installs
# this script in <prefix>/bin, so detect that layout as well.  This keeps the
# normal local workflow unchanged while making the installed script runnable
# without command-line path overrides.
if [ -x "$ROOT_DIR/curl-build/prefix/bin/curl" ]; then
  DEFAULT_PREFIX="$ROOT_DIR/curl-build/prefix"
elif [ -x "$(dirname "$ROOT_DIR")/bin/curl" ]; then
  DEFAULT_PREFIX="$(dirname "$ROOT_DIR")"
elif [ -x /opt/byo-curl/bin/curl ]; then
  DEFAULT_PREFIX="/opt/byo-curl"
else
  DEFAULT_PREFIX="$ROOT_DIR/curl-build/prefix"
fi

# The suite can test either the default local build prefix or explicit paths
# supplied by CI, Docker, or a developer comparing another curl binary.
CURL_BIN="${CURL_BIN:-}"
CURL_CONFIG="${CURL_CONFIG:-}"
PREFIX_DIR="${PREFIX_DIR:-}"
TIMEOUT="${TIMEOUT:-20}"
SKIP_NETWORK="${SKIP_NETWORK:-0}"
RUN_PUBLIC_TESTS="${RUN_PUBLIC_TESTS:-0}"
SKIP_FIXTURES="${SKIP_FIXTURES:-0}"
SKIP_LDAP="${SKIP_LDAP:-0}"
CHECK_PINNED_VERSIONS="${CHECK_PINNED_VERSIONS:-1}"
# Maximum number of independent network-check groups in flight. Set to 1 for
# serial diagnostics; the default balances runtime against public endpoint use.
NETWORK_JOBS="${NETWORK_JOBS:-4}"

# Public endpoints used by the network checks. They are intentionally
# configurable because protocol test services sometimes move or rate-limit.
HTTP1_URL="${HTTP1_URL:-https://example.com/}"
HTTP2_URL="${HTTP2_URL:-https://www.cloudflare.com/}"
HTTP3_URL="${HTTP3_URL:-https://www.cloudflare.com/}"
ECH_URL="${ECH_URL:-https://crypto.cloudflare.com/cdn-cgi/trace}"
DOH_URL="${DOH_URL:-https://cloudflare-dns.com/dns-query}"
CARES_DNS_SERVER="${CARES_DNS_SERVER:-1.1.1.1}"
CARES_DNS_URL="${CARES_DNS_URL:-https://example.com/}"
COMPRESSION_URL="${COMPRESSION_URL:-https://www.cloudflare.com/}"
LDAPS_URL="${LDAPS_URL:-ldaps://db.debian.org/uid=joey,ou=users,dc=debian,dc=org?cn}"

# Optional protocol endpoints. Emptying one of these variables skips that
# protocol-specific check without disabling all network tests.
FTP_TEST_URL="${FTP_TEST_URL-ftp://demo:password@test.rebex.net/}"
SFTP_TEST_URL="${SFTP_TEST_URL-sftp://demo:password@test.rebex.net/}"
SCP_TEST_URL="${SCP_TEST_URL-scp://demo:password@test.rebex.net/readme.txt}"
WS_TEST_URL="${WS_TEST_URL-wss://echo.websocket.org/}"

pass_count=0
fail_count=0
skip_count=0

tmpdir="$(mktemp -d)" || {
  printf 'Unable to create temporary directory with mktemp.\n' >&2
  exit 1
}
cleanup() {
  rm -rf "$tmpdir"
}
trap cleanup EXIT
trap 'cleanup; exit 129' HUP
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# Keep output readable in terminals while leaving logs plain in non-TTY runs.
green=
red=
yellow=
reset=
if [ -t 1 ]; then
  green=$(printf '\033[32m')
  red=$(printf '\033[31m')
  yellow=$(printf '\033[33m')
  reset=$(printf '\033[0m')
fi

usage() {
  cat <<'EOF'
Usage:
  ./test-curl.sh [--local] [--curl-bin PATH] [--curl-config PATH] [--prefix PATH]

Options:
  --local             Test the local build prefix. This is the default.
  --curl-bin PATH     Local curl binary to test.
  --curl-config PATH  Local curl-config binary to test.
  --prefix PATH       Install prefix for binaries, linkage, and build metadata.
  --help              Show this help text.

Useful environment variables:
  SKIP_NETWORK=1      Run only metadata/linkage checks.
  RUN_PUBLIC_TESTS=1  Also exercise external protocol endpoints.
  SKIP_FIXTURES=1     Skip the loopback HTTPS fixture.
  SKIP_LDAP=1         Skip the public LDAPS query.
  TIMEOUT=20          Per-request timeout. WebSocket always uses 5 seconds.
  NETWORK_JOBS=4      Maximum concurrent network-check groups.
  BUILD_MANIFEST=PATH Resolved versions. Defaults to PREFIX/share/byo-curl/build-manifest.
  BUILD_CONFIG=PATH   Build script from a legacy build without a manifest.
  CHECK_PINNED_VERSIONS=0
                      Skip version comparisons. Other checks still run.
  CARES_DNS_SERVER=1.1.1.1
                      DNS server used by the c-ares runtime check.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --local)
      shift
      ;;
    --curl-bin)
      if [ "$#" -lt 2 ]; then
        printf 'Missing value for --curl-bin\n' >&2
        exit 2
      fi
      CURL_BIN="$2"
      shift 2
      ;;
    --curl-config)
      if [ "$#" -lt 2 ]; then
        printf 'Missing value for --curl-config\n' >&2
        exit 2
      fi
      CURL_CONFIG="$2"
      shift 2
      ;;
    --prefix)
      if [ "$#" -lt 2 ]; then
        printf 'Missing value for --prefix\n' >&2
        exit 2
      fi
      PREFIX_DIR="$2"
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      printf 'Unknown option: %s\n\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

PREFIX_DIR="${PREFIX_DIR:-$DEFAULT_PREFIX}"
CURL_BIN="${CURL_BIN:-$PREFIX_DIR/bin/curl}"
CURL_CONFIG="${CURL_CONFIG:-$PREFIX_DIR/bin/curl-config}"
BUILD_MANIFEST="${BUILD_MANIFEST:-$PREFIX_DIR/share/byo-curl/build-manifest}"
BUILD_CONFIG="${BUILD_CONFIG:-$PREFIX_DIR/share/byo-curl/build-curl.sh}"

pass() {
  if [ "${IN_PARALLEL:-0}" = 1 ]; then
    printf 'PASS %s\n' "$1"
  else
    printf '%sPASS%s %s\n' "$green" "$reset" "$1"
  fi
  pass_count=$((pass_count + 1))
}

fail() {
  if [ "${IN_PARALLEL:-0}" = 1 ]; then
    printf 'FAIL %s\n' "$1"
  else
    printf '%sFAIL%s %s\n' "$red" "$reset" "$1"
  fi
  if [ "$#" -gt 1 ] && [ -n "$2" ]; then
    printf '     %s\n' "$2"
  fi
  fail_count=$((fail_count + 1))
}

skip() {
  if [ "${IN_PARALLEL:-0}" = 1 ]; then
    printf 'SKIP %s\n' "$1"
  else
    printf '%sSKIP%s %s\n' "$yellow" "$reset" "$1"
  fi
  if [ "$#" -gt 1 ] && [ -n "$2" ]; then
    printf '     %s\n' "$2"
  fi
  skip_count=$((skip_count + 1))
}

require_file() {
  require_file_name="$1"
  require_file_path="$2"

  if [ -x "$require_file_path" ]; then
    pass "$require_file_name"
  else
    fail "$require_file_name" "missing executable: $require_file_path"
  fi
}

require_target_executable() {
  require_file "$1" "$2"
}

contains() {
  case "$1" in
    *"$2"*) return 0 ;;
    *) return 1 ;;
  esac
}

assert_contains() {
  if contains "$2" "$3"; then
    pass "$1"
  else
    fail "$1" "expected to find: $3"
  fi
}

assert_not_contains() {
  if contains "$2" "$3"; then
    fail "$1" "unexpectedly found: $3"
  else
    pass "$1"
  fi
}

contains_exact_line() {
  printf '%s\n' "$1" | grep -F -x -- "$2" >/dev/null 2>&1
}

assert_exact_entry() {
  if contains_exact_line "$2" "$3"; then
    pass "$1"
  else
    fail "$1" "expected exact entry: $3"
  fi
}

curl_capture() {
  run_curl --silent --show-error --max-time "$TIMEOUT" "$@"
}

curl_status_version() {
  run_curl --silent --show-error --max-time "$TIMEOUT" \
    --output /dev/null --write-out '%{http_code} %{http_version}' "$@"
}

run_curl() {
  "$CURL_BIN" -q "$@"
}

run_in_target() {
  entrypoint="$1"
  shift

  "$entrypoint" "$@"
}

target_has_command() {
  command -v "$1" >/dev/null 2>&1
}

check_status_version() {
  # Fetch a URL and assert both a successful status code and the negotiated HTTP
  # version. This catches regressions where a protocol is compiled in but not
  # actually usable against a real endpoint.
  csv_name="$1"
  csv_expected_version="$2"
  shift 2

  if csv_output="$(curl_status_version "$@" 2>&1)"; then
    csv_code=${csv_output%% *}
    csv_version=${csv_output#* }
    case "$csv_code" in
      2[0-9][0-9]) csv_success=1 ;;
      *) csv_success=0 ;;
    esac
    if [ "$csv_success" = 1 ] && [ "$csv_version" = "$csv_expected_version" ]; then
      pass "$csv_name"
    else
      fail "$csv_name" "got HTTP $csv_code over version $csv_version"
    fi
  else
    fail "$csv_name" "$csv_output"
  fi
}

run_text_check() {
  # Use for checks where curl's response body or trace output should contain a
  # small stable marker.
  rtc_name="$1"
  rtc_needle="$2"
  shift 2

  if rtc_output="$(curl_capture "$@" 2>&1)"; then
    if contains "$rtc_output" "$rtc_needle"; then
      pass "$rtc_name"
    else
      fail "$rtc_name" "response did not contain: $rtc_needle"
    fi
  else
    fail "$rtc_name" "$rtc_output"
  fi
}

run_optional_url_check() {
  # Protocol checks such as FTP/SFTP/SCP are useful but endpoint-dependent. A
  # caller can set the URL to an empty string to skip a single protocol.
  rouc_name="$1"
  rouc_url="$2"
  shift 2

  if [ -z "$rouc_url" ]; then
    skip "$rouc_name" "set ${rouc_name}_URL or the documented protocol-specific variable to enable"
    return
  fi

  if rouc_output="$(curl_capture "$@" --output /dev/null "$rouc_url" 2>&1)"; then
    pass "$rouc_name"
  else
    fail "$rouc_name" "$rouc_output"
  fi
}

run_header_check() {
  # Header-based checks are used for content negotiation so the body does not
  # need to be downloaded or parsed.
  rhc_name="$1"
  rhc_needle="$2"
  shift 2
  rhc_safe_name=$(printf '%s' "$rhc_name" | tr -c '[:alnum:]_' '_')
  rhc_headers_file="$tmpdir/$rhc_safe_name.headers"

  if rhc_output="$(curl_capture --dump-header "$rhc_headers_file" --output /dev/null "$@" 2>&1)"; then
    if grep -qi "$rhc_needle" "$rhc_headers_file"; then
      pass "$rhc_name"
    else
      fail "$rhc_name" "response headers did not contain: $rhc_needle"
    fi
  else
    fail "$rhc_name" "$rhc_output"
  fi
}

run_ws_check() {
  # The public websocket endpoint keeps the connection open long enough for curl
  # to hit the timeout after receiving a server banner. Treat that as success.
  rws_name="$1"
  rws_url="$2"

  if [ -z "$rws_url" ]; then
    skip "$rws_name" "set WS_TEST_URL to enable"
    return
  fi

  rws_output="$(run_curl --silent --show-error --max-time 5 "$rws_url" 2>&1)"
  rws_rc=$?
  if [ "$rws_rc" -eq 0 ]; then
    pass "$rws_name"
  elif [ "$rws_rc" -eq 28 ] && contains "$rws_output" 'Request served by'; then
    pass "$rws_name"
  else
    fail "$rws_name" "$rws_output"
  fi
}

run_parallel_check() {
  rpc_name="$1"
  shift
  # Wait for the current batch before starting another so NETWORK_JOBS is a
  # strict upper bound without losing the output needed for the final summary.
  if [ "$parallel_count" -ge "$NETWORK_JOBS" ]; then
    collect_parallel_checks
    parallel_workers=
    parallel_count=0
  fi
  # Child output is collected from a file, so keep it free of terminal escape
  # sequences. The collector uses the PASS/FAIL/SKIP prefix to update totals.
  (IN_PARALLEL=1 "$@") >"$tmpdir/$rpc_name.log" 2>&1 &
  parallel_workers="$parallel_workers $!:$rpc_name"
  parallel_count=$((parallel_count + 1))
}

collect_parallel_checks() {
  # Functions run in background subshells, so their counter updates do not
  # reach this shell. Rebuild those totals from their plain-text result logs.
  for cpc_worker in $parallel_workers; do
    cpc_name=${cpc_worker#*:}
    if wait "${cpc_worker%%:*}"; then
      :
    else
      cpc_status=$?
      fail "network group $cpc_name exited unexpectedly" "exit status: $cpc_status"
    fi
    cpc_log="$tmpdir/$cpc_name.log"
    if [ ! -r "$cpc_log" ]; then
      fail "network group $cpc_name log" "missing log: $cpc_log"
      continue
    fi
    while IFS= read -r cpc_line || [ -n "$cpc_line" ]; do
      case "$cpc_line" in
        PASS\ *)
          printf '%sPASS%s%s\n' "$green" "$reset" "${cpc_line#PASS}"
          pass_count=$((pass_count + 1))
          ;;
        FAIL\ *)
          printf '%sFAIL%s%s\n' "$red" "$reset" "${cpc_line#FAIL}"
          fail_count=$((fail_count + 1))
          ;;
        SKIP\ *)
          printf '%sSKIP%s%s\n' "$yellow" "$reset" "${cpc_line#SKIP}"
          skip_count=$((skip_count + 1))
          ;;
        *) printf '%s\n' "$cpc_line" ;;
      esac
    done <"$cpc_log"
  done
}

write_fixture_response() {
  fixture_response="$1"
  fixture_payload="$2"
  shift 2
  fixture_length="$(wc -c <"$fixture_payload")"
  {
    printf 'HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: %s\r\n' "$fixture_length"
    printf '%s\r\n' "$@"
    printf '\r\n'
    cat "$fixture_payload"
  } >"$fixture_response"
}

serve_fixture_responses() {
  fixture_bin="$(cd "$PREFIX_DIR/bin" && pwd)"
  cd "$fixture_dir"
  mkdir responses
  printf '%s\n' 'byo-curl compression fixture' >body
  gzip -c <body >gzip-body
  "$fixture_bin/brotli" -c <body >br-body
  write_fixture_response responses/gzip gzip-body 'Content-Encoding: gzip'
  write_fixture_response responses/br br-body 'Content-Encoding: br'
  write_fixture_response responses/cache body \
    'Strict-Transport-Security: max-age=120' 'Alt-Svc: h3=":443"; ma=120'

  "$fixture_bin/openssl" req -config /dev/null -x509 -newkey rsa:2048 \
    -nodes -days 1 -subj /CN=localhost -addext subjectAltName=DNS:localhost \
    -keyout key.pem -out cert.pem
  # Serve complete HTTP responses over TLS from a directory containing only
  # the fixture responses. OpenSSL reports the loopback port it allocated.
  cd responses
  exec "$fixture_bin/openssl" s_server -accept 127.0.0.1:0 \
    -cert ../cert.pem -key ../key.pem -HTTP -http_server_binmode </dev/null
}

fixture_checks() {
  fixture_dir="$tmpdir/https"
  mkdir "$fixture_dir" || return 1
  (set -e; serve_fixture_responses) >"$fixture_dir/server.log" 2>&1 &
  fixture_pid=$!
  # This group runs in its own shell. Shut down the fixture before it exits.
  trap 'kill "$fixture_pid" 2>/dev/null; wait "$fixture_pid" 2>/dev/null || :' EXIT
  trap 'exit 1' HUP INT TERM
  fixture_port=
  fixture_attempt=0
  while kill -0 "$fixture_pid" 2>/dev/null && [ "$fixture_attempt" -lt 50 ]; do
    fixture_port="$(sed -n 's/^ACCEPT 127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$fixture_dir/server.log")"
    [ -n "$fixture_port" ] && break
    sleep 0.1
    fixture_attempt=$((fixture_attempt + 1))
  done
  if [ -z "$fixture_port" ]; then
    fail "loopback HTTPS fixture startup" "$(cat "$fixture_dir/server.log")"
    return
  fi

  fixture_url="https://localhost:$fixture_port"
  set -- --http1.1 --noproxy '*' --resolve "localhost:$fixture_port:127.0.0.1" \
    --cacert "$fixture_dir/cert.pem" --fail
  for fixture_encoding in gzip br; do
    if fixture_body="$(curl_capture "$@" --compressed --header "Accept-Encoding: $fixture_encoding" \
      --trace-ascii "$fixture_dir/trace" --dump-header "$fixture_dir/headers" \
      "$fixture_url/$fixture_encoding" 2>&1)" &&
      [ "$(trace_accept_encoding <"$fixture_dir/trace")" = "$fixture_encoding" ] &&
      [ "$fixture_body" = "byo-curl compression fixture" ] &&
      tr -d '\r' <"$fixture_dir/headers" | grep -iqx "content-encoding: $fixture_encoding"; then
      pass "loopback $fixture_encoding negotiation and decoding"
    else
      fail "loopback $fixture_encoding negotiation and decoding" "$fixture_body"
    fi
  done
  if fixture_trace="$(curl_capture "$@" --trace-ascii - --compressed --output /dev/null "$fixture_url/cache" 2>&1)"; then
    check_encoding_tokens loopback "$(printf '%s\n' "$fixture_trace" | trace_accept_encoding)"
  else
    fail "loopback Accept-Encoding request" "$fixture_trace"
  fi
  network_cache_checks loopback "$fixture_url/cache" "$@"
}

network_http_checks() {
  check_status_version "HTTPS over HTTP/1.1" '1.1' --http1.1 "$HTTP1_URL"
  check_status_version "HTTPS over HTTP/2" '2' --http2 "$HTTP2_URL"
  check_status_version "HTTPS over HTTP/3" '3' --http3-only --tlsv1.3 "$HTTP3_URL"
  check_status_version "c-ares DNS server override" '1.1' \
    --http1.1 --dns-servers "$CARES_DNS_SERVER" "$CARES_DNS_URL"
}

network_compression_checks() {
  run_header_check "gzip negotiation" '^content-encoding: gzip' \
    --compressed --header 'Accept-Encoding: gzip' "$COMPRESSION_URL"
  run_header_check "Brotli negotiation" '^content-encoding: br' \
    --compressed --header 'Accept-Encoding: br' "$COMPRESSION_URL"
  zstd_trace="$(curl_capture --http1.1 --trace-ascii - --compressed --output /dev/null "$COMPRESSION_URL" 2>&1)"
  zstd_rc=$?
  if [ "$zstd_rc" -ne 0 ]; then
    fail "zstd Accept-Encoding request" "$zstd_trace"
    return
  fi
  check_encoding_tokens public "$(printf '%s\n' "$zstd_trace" | trace_accept_encoding)"
}

trace_accept_encoding() {
  sed -n 's/.*Accept-Encoding:[[:space:]]*//p' | head -n 1
}

check_encoding_tokens() {
  encoding_scope="$1"
  encoding_tokens="$(printf '%s\n' "$2" | tr ',' '\n' \
    | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  for encoding_token in deflate gzip br zstd; do
    assert_exact_entry "$encoding_scope Accept-Encoding includes $encoding_token" "$encoding_tokens" "$encoding_token"
  done
}

network_ech_check() {
  # Test the handshake, independently of the endpoint's HTTP status/body.
  # Discard the body so it cannot supply a false success marker. These
  # diagnostics are emitted by the OpenSSL backend built into this image.
  ech_output="$(curl_capture --verbose --output /dev/null --tlsv1.3 --ech hard --doh-url "$DOH_URL" "$ECH_URL" 2>&1)"
  ech_rc=$?
  if [ "$ech_rc" -eq 0 ]; then
    assert_contains "ECH encrypts SNI" "$ech_output" "* ECH: result 'succeeded' ("
    assert_contains "ECH endpoint used TLS 1.3" "$ech_output" '* SSL connection using TLSv1.3 /'
  else
    fail "ECH request" "$ech_output"
  fi
}

network_cache_checks() {
  cache_scope="$1"
  cache_url="$2"
  shift 2
  hsts_file="$tmpdir/$cache_scope-hsts.txt"
  if curl_capture "$@" --hsts "$hsts_file" --output /dev/null "$cache_url" >/dev/null 2>&1 && grep -Eq '^[[:space:]]*[^#[:space:]]' "$hsts_file"; then
    pass "$cache_scope HSTS cache file populated"
  else
    fail "$cache_scope HSTS cache file populated" "no HSTS data written to $hsts_file"
  fi

  alt_svc_file="$tmpdir/$cache_scope-alt-svc.txt"
  if curl_capture "$@" --alt-svc "$alt_svc_file" --output /dev/null "$cache_url" >/dev/null 2>&1 &&
    awk '$1 !~ /^#/ && $4 == "h3" { found = 1 } END { exit !found }' "$alt_svc_file"; then
    pass "$cache_scope Alt-Svc cache records HTTP/3"
  else
    fail "$cache_scope Alt-Svc cache records HTTP/3" "no h3 entry written to $alt_svc_file"
  fi
}

network_optional_checks() {
  if [ "$SKIP_LDAP" = "1" ]; then
    skip "LDAPS query" "SKIP_LDAP=1"
  else
    run_text_check "LDAPS query" 'DN: uid=joey,ou=users,dc=debian,dc=org' "$LDAPS_URL"
  fi
  run_optional_url_check "FTP_TEST" "$FTP_TEST_URL"
  run_optional_url_check "SFTP_TEST" "$SFTP_TEST_URL" --insecure
  run_optional_url_check "SCP_TEST" "$SCP_TEST_URL" --insecure
  run_ws_check "WS_TEST" "$WS_TEST_URL"
}

skip_checks() {
  skip_reason="$1"
  shift
  for skip_name do
    skip "$skip_name" "$skip_reason"
  done
}

skip_fixture_checks() {
  skip_checks "$1" \
    "loopback gzip negotiation and decoding" \
    "loopback br negotiation and decoding" \
    "loopback Accept-Encoding includes deflate" \
    "loopback Accept-Encoding includes gzip" \
    "loopback Accept-Encoding includes br" \
    "loopback Accept-Encoding includes zstd" \
    "loopback HSTS cache file populated" \
    "loopback Alt-Svc cache records HTTP/3"
}

skip_public_checks() {
  skip_checks "$1" \
    "HTTPS over HTTP/1.1" \
    "HTTPS over HTTP/2" \
    "HTTPS over HTTP/3" \
    "c-ares DNS server override" \
    "gzip negotiation" \
    "Brotli negotiation" \
    "public Accept-Encoding includes deflate" \
    "public Accept-Encoding includes gzip" \
    "public Accept-Encoding includes br" \
    "public Accept-Encoding includes zstd" \
    "ECH encrypts SNI" \
    "ECH endpoint used TLS 1.3" \
    "public HSTS cache file populated" \
    "public Alt-Svc cache records HTTP/3" \
    "LDAPS query" \
    "FTP_TEST" \
    "SFTP_TEST" \
    "SCP_TEST" \
    "WS_TEST"
}

manifest_value() {
  manifest_name="$1"
  if [ -r "$BUILD_MANIFEST" ]; then
    sed -n 's/^'"$manifest_name"'=//p' "$BUILD_MANIFEST" | head -n 1
  else
    # Older builds can use their original defaults through BUILD_CONFIG.
    sed -n 's/^'"$manifest_name"'="${'"$manifest_name"':-\([^}]*\)}".*/\1/p' "$BUILD_CONFIG"
  fi
}

strip_v() {
  printf '%s\n' "${1#v}"
}

openssl_runtime_version() {
  # OpenSSL's Git tag is openssl-X.Y.Z, but curl reports OpenSSL/X.Y.Z.
  printf '%s\n' "${1#openssl-}"
}

openldap_version() {
  olv_value=${1#OPENLDAP_REL_ENG_}
  printf '%s\n' "$olv_value" | tr '_' '.'
}

check_pinned_versions() {
  # Use the completed build's resolved values, including environment overrides.
  if [ ! -r "$BUILD_MANIFEST" ] && [ ! -r "$BUILD_CONFIG" ]; then
    fail "build version metadata exists" "missing manifest: $BUILD_MANIFEST"
    return
  fi

  cpv_curl="$(manifest_value CURL_VERSION)"
  cpv_curl="$(printf '%s\n' "${cpv_curl#curl-}" | tr '_' '.')"
  cpv_curl_suffix="$(manifest_value CURL_BUILD_SUFFIX)"
  cpv_openssl="$(openssl_runtime_version "$(manifest_value OPENSSL_VERSION)")"
  cpv_nghttp2="$(strip_v "$(manifest_value NGHTTP2_VERSION)")"
  cpv_nghttp3="$(strip_v "$(manifest_value NGHTTP3_VERSION)")"
  cpv_ngtcp2="$(strip_v "$(manifest_value NGTCP2_VERSION)")"
  cpv_zlib="$(strip_v "$(manifest_value ZLIB_VERSION)")"
  cpv_cares="$(strip_v "$(manifest_value CARES_VERSION)")"
  cpv_brotli="$(strip_v "$(manifest_value BROTLI_VERSION)")"
  cpv_zstd="$(strip_v "$(manifest_value ZSTD_VERSION)")"
  cpv_libidn2="$(strip_v "$(manifest_value LIBIDN2_VERSION)")"
  cpv_libpsl="$(manifest_value LIBPSL_VERSION)"
  cpv_libssh="$(manifest_value LIBSSH_VERSION)"
  cpv_libssh="${cpv_libssh#libssh-}"
  cpv_openldap="$(openldap_version "$(manifest_value OPENLDAP_VERSION)")"
  cpv_krb5="$(manifest_value KRB5_VERSION)"
  cpv_krb5="${cpv_krb5#krb5-}"
  cpv_krb5="${cpv_krb5%-final}"

  cpv_missing=0
  for cpv_value in "$cpv_curl" "$cpv_curl_suffix" "$cpv_openssl" "$cpv_nghttp2" "$cpv_nghttp3" "$cpv_ngtcp2" "$cpv_zlib" \
                   "$cpv_cares" "$cpv_brotli" "$cpv_zstd" "$cpv_libidn2" "$cpv_libpsl" \
                   "$cpv_libssh" "$cpv_openldap" "$cpv_krb5"; do
    if [ -z "$cpv_value" ]; then
      cpv_missing=1
    fi
  done

  if [ "$cpv_missing" = "1" ]; then
    fail "build metadata has dependency versions" "could not read all versions from $BUILD_MANIFEST or $BUILD_CONFIG"
    return
  fi

  # Match complete version tokens so a wrong patch version or build suffix
  # cannot pass merely because it starts with the expected version.
  cpv_curl_expected="$cpv_curl-$cpv_curl_suffix"
  cpv_curl_actual="$(printf '%s\n' "$version_output" | awk 'NR == 1 && $1 == "curl" { print $2 }')"
  # libssh appends build capabilities such as /openssl/zlib after its version.
  cpv_version_tokens="$(printf '%s\n' "$version_output" | head -n 1 | tr ' ' '\n' \
    | sed 's|^\(libssh/[^/]*\)/.*|\1|')"
  assert_exact_entry "curl version matches $cpv_curl_expected" "$cpv_curl_actual" "$cpv_curl_expected"
  assert_exact_entry "libcurl version matches $cpv_curl_expected" "$cpv_version_tokens" "libcurl/$cpv_curl_expected"

  for needle in \
    "OpenSSL/$cpv_openssl" \
    "zlib/$cpv_zlib" \
    "c-ares/$cpv_cares" \
    "brotli/$cpv_brotli" \
    "zstd/$cpv_zstd" \
    "libidn2/$cpv_libidn2" \
    "libpsl/$cpv_libpsl" \
    "libssh/$cpv_libssh" \
    "nghttp2/$cpv_nghttp2" \
    "ngtcp2/$cpv_ngtcp2" \
    "nghttp3/$cpv_nghttp3" \
    "OpenLDAP/$cpv_openldap"; do
    assert_exact_entry "version reports $needle" "$cpv_version_tokens" "$needle"
  done

  if [ -x "$PREFIX_DIR/bin/krb5-config" ]; then
    if cpv_krb5_output="$(run_in_target "$PREFIX_DIR/bin/krb5-config" --version 2>&1)"; then
      cpv_krb5_tokens="$(printf '%s\n' "$cpv_krb5_output" | tr ' ' '\n')"
      assert_exact_entry "krb5-config reports $cpv_krb5" "$cpv_krb5_tokens" "$cpv_krb5"
    else
      fail "krb5-config --version" "$cpv_krb5_output"
    fi
  else
    fail "krb5-config exists" "missing executable: $PREFIX_DIR/bin/krb5-config"
  fi
}

printf 'Testing curl binary: %s\n\n' "$CURL_BIN"

require_target_executable "curl binary exists" "$CURL_BIN"
require_target_executable "curl-config exists" "$CURL_CONFIG"

if [ ! -x "$CURL_BIN" ]; then
  printf '\nCannot continue without a curl binary.\n' >&2
  exit 1
fi

if ! version_output="$(run_curl --version 2>&1)"; then
  fail "curl --version" "$version_output"
fi
config_features="$(run_in_target "$CURL_CONFIG" --features 2>&1)"
config_features_rc=$?
if [ "$config_features_rc" -ne 0 ]; then
  fail "curl-config --features" "$config_features"
fi
config_protocols_raw="$(run_in_target "$CURL_CONFIG" --protocols 2>&1)"
config_protocols_rc=$?
if [ "$config_protocols_rc" -ne 0 ]; then
  fail "curl-config --protocols" "$config_protocols_raw"
  config_protocols=
else
  config_protocols="$(printf '%s\n' "$config_protocols_raw" | tr '[:upper:]' '[:lower:]')"
fi
version_features="$(printf '%s\n' "$version_output" | sed -n 's/^Features: //p' | tr ' ' '\n')"
version_protocols="$(printf '%s\n' "$version_output" | sed -n 's/^Protocols: //p' | tr ' ' '\n')"

printf '%s\n\n' "$version_output"

if [ "$CHECK_PINNED_VERSIONS" = "1" ]; then
  # These checks prove the expected libraries were compiled into this curl, not
  # merely that a feature name appeared in curl-config output.
  check_pinned_versions
else
  skip "pinned dependency version checks" "CHECK_PINNED_VERSIONS=0"
fi

# libssh and libssh2 provide the same curl protocols but are distinct libraries.
assert_not_contains "version does not report libssh2" "$version_output" 'libssh2'

for feature in ECH GSS-API HTTP2 HTTP3 HTTPSRR IDN Kerberos PSL SPNEGO SSL brotli zstd; do
  assert_exact_entry "curl-config feature $feature enabled" "$config_features" "$feature"
  assert_exact_entry "curl --version feature $feature enabled" "$version_features" "$feature"
done

for protocol in http https ldap ldaps scp sftp ws wss; do
  assert_exact_entry "curl-config protocol $protocol enabled" "$config_protocols" "$protocol"
  assert_exact_entry "curl --version protocol $protocol enabled" "$version_protocols" "$protocol"
done

if target_has_command ldd; then
  # Check the resolved paths, including OpenSSL in the prefix's lib64 directory.
  if ldd_output="$(run_in_target ldd "$CURL_BIN" 2>&1)"; then
    assert_not_contains "ldd resolves all libraries" "$ldd_output" 'not found'
    for library in libcurl libssl libcrypto libnghttp2 libngtcp2 libnghttp3 \
      libssh libcares libgssapi_krb5 libkrb5; do
      if contains "$ldd_output" "=> $PREFIX_DIR/lib/$library.so" ||
         contains "$ldd_output" "=> $PREFIX_DIR/lib64/$library.so"; then
        pass "ldd uses prefix $library"
      else
        fail "ldd uses prefix $library" "expected $library.so under $PREFIX_DIR/lib or $PREFIX_DIR/lib64"
      fi
    done
    assert_not_contains "ldd does not use libssh2" "$ldd_output" 'libssh2'
  else
    fail "ldd examines curl" "$ldd_output"
  fi
else
  skip "ldd checks" "ldd is not available in target"
fi

if target_has_command readelf; then
  # RUNPATH lets the installed curl find the libraries built into its prefix.
  readelf_output="$(run_in_target readelf -d "$CURL_BIN" 2>&1)"
  runpath="$(printf '%s\n' "$readelf_output" | sed -n 's/.*(RUNPATH).*\[\([^]]*\)\].*/\1/p')"
  if contains ":$runpath:" ":$PREFIX_DIR/lib:" || contains ":$runpath:" ":$PREFIX_DIR/lib64:"; then
    pass "curl has prefix RUNPATH"
  elif [ -r "$BUILD_CONFIG" ] && contains ":${LD_LIBRARY_PATH:-}:" ":$PREFIX_DIR/lib:"; then
    pass "legacy curl loads prefix libraries via LD_LIBRARY_PATH"
  else
    fail "curl has prefix RUNPATH" "expected RUNPATH to contain: $PREFIX_DIR/lib"
  fi
else
  skip "RUNPATH check" "readelf is not available in target"
fi

if [ "$SKIP_NETWORK" = "1" ]; then
  skip_fixture_checks "SKIP_NETWORK=1"
  skip_public_checks "SKIP_NETWORK=1"
else
  # Network checks exercise protocol behavior that cannot be proven from
  # --version output alone.
  case "$NETWORK_JOBS" in
    ''|*[!0-9]*) network_jobs_valid=0 ;;
    *)
      if [ "$NETWORK_JOBS" -gt 0 ]; then
        network_jobs_valid=1
      else
        network_jobs_valid=0
      fi
      ;;
  esac
  if [ "$network_jobs_valid" -ne 1 ]; then
    printf 'NETWORK_JOBS must be a positive integer: %s\n' "$NETWORK_JOBS" >&2
    exit 2
  fi
  parallel_workers=
  parallel_count=0
  if [ "$SKIP_FIXTURES" = "1" ]; then
    skip_fixture_checks "SKIP_FIXTURES=1"
  else
    run_parallel_check loopback fixture_checks
  fi
  if [ "$RUN_PUBLIC_TESTS" = "1" ]; then
    run_parallel_check http network_http_checks
    run_parallel_check compression network_compression_checks
    run_parallel_check ech network_ech_check
    run_parallel_check cache network_cache_checks public "$HTTP2_URL"
    run_parallel_check optional network_optional_checks
  else
    skip_public_checks "RUN_PUBLIC_TESTS=0"
  fi
  collect_parallel_checks
fi

printf '\nSummary: %d passed, %d failed, %d skipped\n' \
  "$pass_count" "$fail_count" "$skip_count"

if [ "$fail_count" -gt 0 ]; then
  exit 1
fi
