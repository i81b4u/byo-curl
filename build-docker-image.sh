#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_NAME="${IMAGE_NAME:-byo-curl}"

# Keep output, tags, and the final build target under this wrapper's control.
docker_options=()
while (($#)); do
  case "$1" in
    --build-arg|--builder|--platform|--progress)
      if (($# < 2)) || [[ "$2" == --* ]]; then
        printf 'Missing value for %s\n' "$1" >&2
        exit 2
      fi
      docker_options+=("$1" "$2")
      shift 2
      ;;
    --build-arg=*|--builder=*|--platform=*|--progress=*|--no-cache)
      docker_options+=("$1")
      shift
      ;;
    --help|-h)
      printf 'Usage: %s [--build-arg NAME=VALUE] [--builder NAME] [--platform PLATFORM] [--progress MODE] [--no-cache]\n' "${0##*/}"
      exit 0
      ;;
    *)
      printf 'Unsupported build option: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

# Defaults are loaded from versions.env inside the build stage. Explicit Docker
# options come last so a command-line build argument can override the environment.
build_args=()
for variable in OPENSSL_VERSION NGHTTP2_VERSION NGHTTP3_VERSION NGTCP2_VERSION \
  CURL_VERSION ZLIB_VERSION CARES_VERSION BROTLI_VERSION ZSTD_VERSION \
  LIBUNISTRING_VERSION LIBUNISTRING_SHA256 LIBIDN2_VERSION LIBIDN2_SHA256 LIBPSL_VERSION \
  LIBSSH_VERSION OPENLDAP_VERSION KRB5_VERSION CURL_BUILD_SUFFIX CURL_RELEASE_DATE; do
  if [[ -v $variable && -n ${!variable} ]]; then
    build_args+=(--build-arg "$variable=${!variable}")
  fi
done

if ! command -v docker >/dev/null 2>&1; then
  printf 'Missing required command: docker\n' >&2
  exit 1
fi

iid_file="$(mktemp)"
trap 'rm -f -- "$iid_file"' EXIT

# Load the candidate by ID. Both the smoke test and version lookup use that
# ID so a concurrent build cannot swap the image that will be tagged.
docker buildx build --load --pull --iidfile "$iid_file" \
  "${build_args[@]}" "${docker_options[@]}" "$ROOT_DIR"
image_id="$(<"$iid_file")"
if [[ ! "$image_id" =~ ^sha256:[a-f0-9]{64}$ ]]; then
  printf 'Could not determine the candidate image ID\n' >&2
  exit 1
fi

test_env=()
for variable in RUN_PUBLIC_TESTS SKIP_LDAP NETWORK_JOBS TIMEOUT HTTP1_URL HTTP2_URL HTTP3_URL \
  ECH_URL DOH_URL CARES_DNS_SERVER CARES_DNS_URL COMPRESSION_URL LDAPS_URL \
  FTP_TEST_URL SFTP_TEST_URL SCP_TEST_URL WS_TEST_URL; do
  if [[ -v $variable ]]; then
    test_env+=(-e "$variable=${!variable}")
  fi
done
test_network=(--network none)
if [[ "${RUN_PUBLIC_TESTS:-0}" == 1 ]]; then
  test_network=()
fi

printf '\nTesting candidate %s\n' "$image_id"
docker run --pull=never --rm "${test_network[@]}" "${test_env[@]}" \
  --entrypoint /opt/byo-curl/bin/test-curl.sh "$image_id"

version_output="$(docker run --pull=never --rm --network none "$image_id" -q --version)"
version="$(sed -n '1s/^curl \([^ ]*\).*/\1/p' <<<"$version_output")"
if [[ ! "$version" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
  printf 'Candidate curl version cannot be used as a Docker tag: %s\n' "$version" >&2
  exit 1
fi

docker tag "$image_id" "$IMAGE_NAME:$version"
docker tag "$image_id" "$IMAGE_NAME:latest"

printf '\nBuilt and tested:\n'
printf '  %s:%s\n' "$IMAGE_NAME" "$version"
printf '  %s:latest\n' "$IMAGE_NAME"
