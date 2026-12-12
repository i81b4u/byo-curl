# syntax=docker/dockerfile:1
FROM ubuntu:26.04 AS base

# Use the same updated Ubuntu base for compilation and runtime.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
    && rm -rf /var/lib/apt/lists/*

FROM base AS build
ARG BUILD_JOBS=2

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
       autoconf automake autopoint bison build-essential ca-certificates cmake \
       curl flex gengetopt gettext git gpgv gperf groff-base libtool perl \
       pkg-config python3 \
    && rm -rf /var/lib/apt/lists/*

COPY build-curl.sh versions.env /build/
ARG OPENSSL_VERSION
ARG NGHTTP2_VERSION
ARG NGHTTP3_VERSION
ARG NGTCP2_VERSION
ARG CURL_VERSION
ARG ZLIB_VERSION
ARG CARES_VERSION
ARG BROTLI_VERSION
ARG ZSTD_VERSION
ARG LIBUNISTRING_VERSION
ARG LIBUNISTRING_SHA256
ARG LIBIDN2_VERSION
ARG LIBIDN2_SHA256
ARG LIBPSL_VERSION
ARG LIBSSH_VERSION
ARG OPENLDAP_VERSION
ARG KRB5_VERSION
ARG CURL_BUILD_SUFFIX
ARG CURL_RELEASE_DATE

# Compile at the final prefix so library, configuration, and module paths
# match between stages. Source trees and toolchains stay in the build stage.
RUN WORK_DIR=/build/work PREFIX=/opt/byo-curl BUILD_CACHE=0 JOBS="$BUILD_JOBS" \
    bash /build/build-curl.sh

FROM base AS runtime

# Binutils and gzip support the installed smoke suite. MIT Kerberos can link
# libkrb5support against Ubuntu's libkeyutils.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
       binutils ca-certificates gzip libkeyutils1 libstdc++6 \
    && rm -f /usr/bin/pebble \
    && rm -rf /var/lib/pebble /var/lib/apt/lists/* \
    && useradd --system --user-group --no-create-home --home-dir /tmp \
       --shell /usr/sbin/nologin byo-curl

COPY --from=build /opt/byo-curl/ /opt/byo-curl/
COPY --chmod=0755 test-curl.sh /opt/byo-curl/bin/test-curl.sh

ENV PATH="/opt/byo-curl/bin:${PATH}"
ENV OPENSSL_MODULES="/opt/byo-curl/lib64/ossl-modules"
ENV SSL_CERT_FILE="/etc/ssl/certs/ca-certificates.crt"
ENV SSL_CERT_DIR="/etc/ssl/certs"

WORKDIR /tmp
USER byo-curl:byo-curl

# Keep direct Docker builds covered as well as builds through the wrapper.
RUN --network=none /opt/byo-curl/bin/test-curl.sh

ENTRYPOINT ["/opt/byo-curl/bin/curl"]
CMD ["--version"]
