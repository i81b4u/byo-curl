# BYO curl build with OpenSSL 4.1, HTTP/2, and HTTP/3

Build a custom curl from pinned upstream Git refs and verified GNU release
archives. The native builder installs into a local prefix. The Docker build
compiles and tests its own Ubuntu 26.04 runtime image.

The resulting curl is built with OpenSSL 4.1, ECH/HTTPS RR, HTTP/2 via nghttp2,
HTTP/3 via ngtcp2/nghttp3, c-ares, zlib, Brotli, zstd, libidn2, libpsl,
libssh, OpenLDAP, and MIT Kerberos/GSS-API.

## Files

- `build-curl.sh` fetches and builds curl plus all pinned dependencies.
- `versions.env` defines the default upstream refs and release archive digests.
- `test-curl.sh` runs post-build smoke tests against the built curl.
- `build-docker-image.sh` builds and tests a candidate image before tagging it.
- `Dockerfile` builds the dependencies and copies the installed prefix into the runtime image.

## Native build prerequisites

On Ubuntu, the build script expects common build tooling such as:

```bash
sudo apt install autoconf automake autopoint binutils bison build-essential ca-certificates \
  cmake curl flex gengetopt gettext git gpgv gperf groff-base gzip libtool perl pkg-config python3
```

`curl` or `wget` downloads the libunistring and libidn2 release archives,
their detached signatures, and the GNU keyring. Each archive is verified
against the signature and the SHA-256 digest in `versions.env` before extraction.

## Build curl

Run:

```bash
./build-curl.sh
```

The script builds under `curl-build/`:

- `curl-build/src` contains Git checkouts and extracted release sources.
- `curl-build/build` contains build directories and fresh copies of the curl
  and OpenLDAP sources. Patches and generated files stay in these copies, so
  you can switch those version pins in the same work directory.
- `curl-build/downloads` caches archives, detached signatures, and the GNU keyring.
- `curl-build/prefix` contains the final installed curl and dependencies.
- `curl-build/state` contains cache keys for successfully completed components.
- `curl-build/logs` contains one numbered log per fetch, patch, and build stage.

### Build progress and logs

The terminal reports the current numbered stage and, when attached to a
terminal, displays a spinner. Full command output is redirected to the
corresponding file in `curl-build/logs/`, keeping normal output concise while
preserving configure and compiler diagnostics. On failure, the script reports
the affected log and prints its final 40 lines.

For example, inspect the curl build log with:

```bash
less curl-build/logs/17-building-curl.log
```

### Repeat builds

Successful components are cached by their source identity, build flags,
dependency cache keys, installation prefix, curl version stamp/date, and the
contents of `build-curl.sh` (including comments). An unchanged rerun reuses
those components and avoids fetching an already available requested Git ref
or libunistring release archive. The
default release date changes daily, so curl itself rebuilds on a later date.
Set a fixed `CURL_RELEASE_DATE` to keep that metadata stable. Compiler/tool
versions and arbitrary source edits are not tracked; use a fresh `WORK_DIR`
and prefix when changing toolchains or diagnosing an upgrade with stale
generated files.

Use these controls when a rebuild or source refresh is needed:

```bash
BUILD_CACHE=0 ./build-curl.sh       # rebuild every component
REFRESH_SOURCES=1 ./build-curl.sh  # refresh Git refs and release downloads
```

The resulting binary is:

```bash
./curl-build/prefix/bin/curl
```

Check it with:

```bash
./curl-build/prefix/bin/curl --version
```

The `Features:` line should include `ECH`, `HTTPSRR`, `GSS-API`, `Kerberos`,
and `SPNEGO`.

## Test curl

After a build, run the smoke test suite:

```bash
./test-curl.sh
```

The default suite checks version stamps, features, protocols, and runtime
linkage. It also starts a loopback HTTPS fixture with the OpenSSL built into
the prefix. The fixture checks gzip and Brotli negotiation and decoding,
advertisement of deflate, gzip, br, and zstd, and the HSTS and Alt-Svc cache
writes. Curl trusts the fixture's temporary certificate for those requests.

Use `RUN_PUBLIC_TESTS=1` to add HTTP/1.1, HTTP/2, HTTP/3, c-ares DNS override,
compression, ECH and TLS 1.3, HSTS, Alt-Svc, LDAPS, FTP, SFTP, SCP, and WSS
checks against configurable public endpoints. Use `SKIP_NETWORK=1` for metadata
and linkage alone, or `SKIP_FIXTURES=1` to skip just the loopback fixture.

```bash
SKIP_NETWORK=1 ./test-curl.sh
RUN_PUBLIC_TESTS=1 ./test-curl.sh
```

The build writes `share/byo-curl/build-manifest` under the install prefix. It
records resolved version overrides, source commits and archive digests, and
the curl suffix and release date. The smoke suite reads that manifest. Use
`BUILD_MANIFEST` to select another manifest, `BUILD_CONFIG` to point to the
original build script for a legacy build, or `CHECK_PINNED_VERSIONS=0` to skip
version comparisons when testing a build without version metadata.

For a custom install prefix, use `--prefix`. Use `--curl-bin` and
`--curl-config` to select individual executables.

```bash
./test-curl.sh --prefix "$PWD/out/prefix"
```

Run `./test-curl.sh --help` for command-line options and common environment
controls. `TIMEOUT` defaults to 20 seconds per request; the WebSocket check
uses a fixed five-second timeout. `SKIP_LDAP=1` skips just the LDAPS query.

The local-only mode reports each omitted network assertion as `SKIP`, so its
summary still shows exactly which coverage was not run.

Network checks are grouped by protocol area and run concurrently by default.
`NETWORK_JOBS` limits how many groups can run at once; the default is `4` and
`NETWORK_JOBS=1` runs them serially when diagnosing a service or constrained
network. `PASS`, `FAIL`, and `SKIP` use green, red, and yellow status labels in
an interactive terminal. Output redirected to a file remains plain text.

```bash
RUN_PUBLIC_TESTS=1 NETWORK_JOBS=1 ./test-curl.sh
```

The smoke test confirms MIT Kerberos/GSS-API support is present, reported by
curl, and linked from `curl-build/prefix`. It does not perform a live
Kerberos/SPNEGO authentication exchange because that requires a configured
Kerberos realm, credentials, and an HTTP/FTP/SOCKS/SSH service that accepts
GSS-API or Negotiate authentication. Validate that separately in the target
Kerberos environment.

FTP, SFTP, SCP, and WSS default to public test endpoints:

- `ftp://demo:password@test.rebex.net/`
- `sftp://demo:password@test.rebex.net/`
- `scp://demo:password@test.rebex.net/readme.txt`
- `wss://echo.websocket.org/`

Override them by providing URLs:

```bash
FTP_TEST_URL=ftp://example.test/path \
SFTP_TEST_URL=sftp://user@example.test/path \
SCP_TEST_URL=scp://user@example.test/path \
WS_TEST_URL=wss://example.test/socket \
RUN_PUBLIC_TESTS=1 ./test-curl.sh
```

Set an optional endpoint to an empty string (for example, `WS_TEST_URL=`) to
skip that protocol check. SSH smoke tests use `--insecure` and therefore do
not verify the server host key.

## Test ECH

Cloudflare's trace endpoint reports whether SNI was encrypted. This test uses
DNS-over-HTTPS so curl can retrieve the HTTPS resource record that carries the
ECHConfigList:

```bash
./curl-build/prefix/bin/curl -v \
  --tlsv1.3 \
  --ech hard \
  --doh-url https://cloudflare-dns.com/dns-query \
  https://crypto.cloudflare.com/cdn-cgi/trace
```

A successful run includes verbose output similar to:

```text
* ECH: result 'succeeded' (...
* SSL connection using TLSv1.3 / ...
```

The automated suite checks these verbose handshake markers and discards the
response body. In this manual trace request, the body can also report:

```text
sni=encrypted
```

## Customization

Most versions and paths can be overridden with environment variables. Examples:

```bash
CURL_BUILD_SUFFIX=mybuild ./build-curl.sh
```

```bash
WORK_DIR="$PWD/out" PREFIX="$PWD/out/prefix" ./build-curl.sh
```

The default curl version stamp is `8.24.0-i81b4u` and the date defaults to the
build date. The numeric version comes from the selected curl source. Override
the suffix and date like this:

```bash
CURL_BUILD_SUFFIX=i81b4u CURL_RELEASE_DATE=2026-12-09 ./build-curl.sh
```

## Docker image

Requires Docker with Buildx and network access to Ubuntu package mirrors and
the upstream sources. The build stage installs curl and its libraries into
`/opt/byo-curl`. The runtime stage copies that prefix and runs curl as the
unprivileged `byo-curl` user. The Docker context contains just the build
inputs, so a native build is optional.

```bash
./build-docker-image.sh --build-arg BUILD_JOBS=4
```

The wrapper loads a single-platform candidate, runs its installed smoke suite
by image ID, and reads the version from the same image. After the checks pass,
the wrapper applies the version tag and `latest`.

```text
byo-curl:8.24.0-i81b4u
byo-curl:latest
```

Use `IMAGE_NAME` to change the repository name. The wrapper accepts
`--build-arg`, `--builder`, `--platform`, `--progress`, and `--no-cache`.
Override pins or curl build metadata through environment variables or build
arguments. The build uses two compiler jobs by default. Docker can reuse a
previous compile layer and its recorded release date. Use `--no-cache` to
refresh package upgrades and rebuild all sources.

For a ready-to-run image, see the [published Docker Hub image](https://hub.docker.com/r/i81b4u/byo-curl).

Run curl from the image:

```bash
docker run --rm byo-curl:latest --version
```

Run the installed smoke test (the image entrypoint normally runs `curl`):

```bash
docker run --rm --network none \
  --entrypoint /opt/byo-curl/bin/test-curl.sh byo-curl:latest
```

Set `RUN_PUBLIC_TESTS=1` on the wrapper to require public checks before tagging,
or run the installed suite with `-e RUN_PUBLIC_TESTS=1` and normal Docker
networking. For an offline metadata and linkage-only run, add `-e SKIP_NETWORK=1`.

Try a TLS 1.3 connection with the MLKEM1024 group on www.google.com
(requires the endpoint to support that group):

```bash
docker run --rm byo-curl:latest \
  --silent --head --tlsv1.3 --curves MLKEM1024 \
  https://www.google.com
```

Run an HTTP/2 test on www.cloudflare.com:

```bash
docker run --rm byo-curl:latest \
  --silent --head --http2 \
  https://www.cloudflare.com
```

Run an HTTP/3 and MLKEM test on www.cloudflare.com:

```bash
docker run --rm byo-curl:latest \
  --silent --head --tlsv1.3 --curves X25519MLKEM768 --http3-only \
  https://www.cloudflare.com
```

Run an ECH test on crypto.cloudflare.com:

```bash
docker run --rm byo-curl:latest \
  --verbose --tlsv1.3 --ech hard \
  --doh-url https://cloudflare-dns.com/dns-query \
  https://crypto.cloudflare.com/cdn-cgi/trace
```

Start a shell inside the runtime image:

```bash
docker run --rm -it --entrypoint /bin/bash byo-curl:latest
```

To change the Docker image name:

```bash
IMAGE_NAME=my-curl ./build-docker-image.sh
```

## Notes

- OpenLDAP `OPENLDAP_REL_ENG_2_7_2` already uses public ASN.1 accessors. For
older version overrides such as 2.6.13, the build script replaces direct CN
structure access with `ASN1_STRING_get0_data()` and `ASN1_STRING_length()`.
These callers only read the certificate data; the patch also upgrades sources
previously patched with `ASN1_STRING_data()`.

- The libunistring and libidn2 release archives include generated configure
  scripts and gnulib files. libunistring builds only the library and header
  subtree. When overriding either version, supply the matching
  `LIBUNISTRING_SHA256` or `LIBIDN2_SHA256`.

- MIT Kerberos is built from the `krb5-1.22.4-final` Git tag. curl is configured
with `--with-gssapi`, which enables GSS-API, Kerberos, and SPNEGO support.
The smoke test verifies the build artifacts and runtime linkage for this support
but leaves live realm authentication to the deployment environment.

- c-ares is built from the `v1.34.9` git tag. curl is configured with
`--enable-ares`, so `AsynchDNS` comes from c-ares instead of the POSIX threaded
resolver. The smoke test exercises this at runtime with curl's `--dns-servers`
option against Cloudflare DNS by default.

- RTMP/librtmp is intentionally not included. curl 8.20.0 removed RTMP support, so
building librtmp would not make this curl support RTMP.

- curl 8.24.0 drops NTLM support. Its OpenSSL backend requires a matching
  subject alternative name in server certificates.

## Expected output

A successful build should report features similar to:

```text
curl 8.24.0-i81b4u ... OpenSSL/4.1.1 ... c-ares/1.34.9 ... nghttp2/1.71.0 ngtcp2/1.26.0 nghttp3/1.19.0 ...
Features: alt-svc AsynchDNS brotli ECH GSS-API HSTS HTTP2 HTTP3 HTTPS-proxy HTTPSRR IDN IPv6 Kerberos Largefile libz PSL SPNEGO SSL threadsafe UnixSockets zstd
```
