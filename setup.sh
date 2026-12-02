#!/usr/bin/env bash
# Resolves and installs the Unity CLI for the setup-unity-cli action.
#
#   setup.sh resolve   reads the release manifest, writes version/platform/
#                      filename/sha256/dir to $GITHUB_OUTPUT, and preinstalled
#                      when a `unity` outside the tool cache has that checksum
#   setup.sh install   downloads (unless the cache already restored it),
#                      verifies the SHA-256, and puts the binary on PATH; with
#                      a preinstalled match it only reports that binary
#   setup.sh license-server
#                      points the machine at a floating license server
#
# Inputs arrive as environment variables, never interpolated into this script,
# so a crafted input cannot inject shell.
set -euo pipefail

CDN_BASE="https://public-cdn.cloud.unity3d.com/hub/prod/cli/"
GLIBC_MIN="2.31"

# Never call fail inside $(...): its ::error line would land in the captured
# value instead of the log, and the step would exit 1 with no message.
fail() {
  # Messages quote rejected input: flatten newlines so it can't start a new
  # workflow command line.
  local msg="${1//[$'\r\n']/ }"
  echo "::error title=setup-unity-cli::$msg"
  exit 1
}

VERSION_RE='^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$'

# HTTPS only, redirects included.
CURL_OPTS=(-fsSL --proto '=https' --proto-redir '=https' --retry 3 --retry-delay 2)
http_get() { curl "${CURL_OPTS[@]}" "$1"; }

# Sets PLATFORM to the runner's manifest key, <os>-<arch> as install.sh names
# them. A global, not an echo, so its fail is not swallowed by a $(...).
detect_platform() {
  local os arch
  case "${RUNNER_OS:-}" in
    Linux) os="linux" ;;
    macOS) os="darwin" ;;
    Windows) os="win32" ;;
    *) fail "Unsupported runner OS: '${RUNNER_OS:-unset}'." ;;
  esac
  case "${RUNNER_ARCH:-}" in
    X64) arch="x64" ;;
    ARM64) arch="arm64" ;;
    *) fail "Unsupported runner architecture: '${RUNNER_ARCH:-unset}'. Supported: X64, ARM64." ;;
  esac
  PLATFORM="${os}-${arch}"
}

# The Linux binaries are built against glibc $GLIBC_MIN. Below it the loader
# dies before main, which in a container job reads as a baffling exit code.
check_glibc() {
  local have=""
  have="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{ print $2 }')" || true
  if [ -z "$have" ]; then
    # Captured first: musl's ldd exits 1, which pipefail would hand to a
    # `ldd | grep` pipeline even when grep matches (same trap as install.sh).
    local ldd_out=""
    ldd_out="$(ldd --version 2>&1)" || true
    if printf '%s' "$ldd_out" | grep -qi musl; then
      fail "This runner uses musl libc (Alpine?). The Unity CLI requires glibc ${GLIBC_MIN} or newer."
    fi
    echo "::warning title=setup-unity-cli::Could not read the glibc version; continuing."
    return 0
  fi
  if ! awk -v have="$have" -v need="$GLIBC_MIN" 'BEGIN {
      split(have, h, "."); split(need, n, ".")
      exit !((h[1] > n[1]) || (h[1] == n[1] && h[2] >= n[2]))
    }'; then
    fail "This runner has glibc ${have}; the Unity CLI requires ${GLIBC_MIN} or newer. Use a newer container image."
  fi
}

# Prints the string at a dotted key path (binaries.linux-x64.sha256), or
# nothing. Plain awk because container images often have neither jq nor
# python3. Escapes are left as written; callers allowlist what they read.
json_get() {
  printf '%s' "$1" | awk -v want="$2" '
  { s = s $0 "\n" }
  END {
    n = length(s); depth = 0
    for (i = 1; i <= n; i++) {
      c = substr(s, i, 1)
      if (c == "{") { depth++; type[depth] = "o"; expect[depth] = 1; key[depth] = "" }
      else if (c == "[") { depth++; type[depth] = "a"; expect[depth] = 0 }
      else if (c == "}" || c == "]") { depth-- }
      else if (c == ",") { if (type[depth] == "o") expect[depth] = 1 }
      else if (c == ":") { expect[depth] = 0 }
      else if (c == "\"") {
        str = ""
        for (j = i + 1; j <= n; j++) {
          d = substr(s, j, 1)
          if (d == "\\") { str = str substr(s, j, 2); j++; continue }
          if (d == "\"") break
          str = str d
        }
        i = j
        if (type[depth] == "o" && expect[depth]) { key[depth] = str; continue }
        p = ""
        for (k = 1; k <= depth; k++) {
          seg = (type[k] == "o") ? key[k] : "[]"
          p = (k == 1) ? seg : p "." seg
        }
        if (p == want) { print str; exit }
      }
    }
  }'
}

# Prints $1 as a POSIX path; on Windows runners, cygpath converts it.
posix_path() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -u "$1"; else printf '%s\n' "$1"; fi
}

# Sets PREINSTALLED to a `unity` already on PATH, outside the action's own
# tool-cache dir, whose SHA-256 is the release binary's ($1). Empty otherwise.
# The hash, not `--version`, decides, so an unverified binary is never run.
find_preinstalled() {
  local want="$1" found cache
  PREINSTALLED=""
  found="$(command -v unity 2>/dev/null)" || return 0
  # Git Bash gives a POSIX path, RUNNER_TOOL_CACHE a Windows one.
  found="$(posix_path "$found")"
  cache="$(posix_path "${RUNNER_TOOL_CACHE:?}")"
  # A relative PATH entry would make the path output relative, and a line
  # break would split the output record.
  case "$found" in /*) ;; *) return 0 ;; esac
  case "$found" in *[$'\n\r']*) return 0 ;; esac
  case "$found" in "$cache/unity-cli/"*) return 0 ;; esac
  [ -f "$found" ] && [ -r "$found" ] || return 0
  if [ "$(sha256_of "$found")" = "$want" ]; then
    PREINSTALLED="$found"
  fi
}

resolve() {
  local version="${INPUT_VERSION:-latest}"
  local channel
  channel="$(printf '%s' "${INPUT_CHANNEL:-stable}" | tr '[:upper:]' '[:lower:]')"

  # Allowlists: both values end up in a URL.
  case "$channel" in
    stable) manifest_file="latest.json" ;;
    beta) manifest_file="latest-beta.json" ;;
    *) fail "Invalid channel '$channel'. Allowed: stable, beta." ;;
  esac
  # [[ =~ ]] anchors to the whole string; grep would accept any one line.
  if [ "$version" != "latest" ] && ! [[ $version =~ $VERSION_RE ]]; then
    fail "Invalid version '$version'. Use 'latest' or an exact version such as 1.0.1."
  fi

  detect_platform
  local platform="$PLATFORM"
  case "$platform" in linux-*) check_glibc ;; esac

  # A pinned version reads its own release manifest; 'latest' reads the
  # channel's. Either way the checksum belongs to the binary we download.
  local url manifest
  if [ "$version" = "latest" ]; then
    url="${CDN_BASE}${manifest_file}"
  else
    url="${CDN_BASE}${version}/latest.json"
  fi
  manifest="$(http_get "$url")" || fail "Could not fetch the release manifest: $url"

  local got filename sha256
  got="$(json_get "$manifest" version)"
  filename="$(json_get "$manifest" "binaries.$platform.filename")"
  sha256="$(json_get "$manifest" "binaries.$platform.sha256")"

  # The manifest's version reaches a URL and a path too, so it gets the same
  # allowlist as the input.
  [[ $got =~ $VERSION_RE ]] \
    || fail "The release manifest has no valid version: $url"
  if [ "$version" != "latest" ] && [ "$got" != "$version" ]; then
    fail "Requested version $version but the manifest reports $got."
  fi
  [ -n "$filename" ] && [ -n "$sha256" ] \
    || fail "Unity CLI $got has no binary for $platform."
  # The filename also ends up in a URL and a path.
  [[ $filename =~ ^[A-Za-z0-9._-]+$ ]] \
    || fail "Unexpected binary name in the manifest: $filename"
  [[ $sha256 =~ ^[0-9a-f]{64}$ ]] \
    || fail "Unexpected checksum in the manifest for $platform."

  pick_sha_tool
  find_preinstalled "$sha256"
  local dir="${RUNNER_TOOL_CACHE:?}/unity-cli/${got}/${platform}"
  {
    echo "version=$got"
    echo "platform=$platform"
    echo "filename=$filename"
    echo "sha256=$sha256"
    echo "dir=$dir"
    echo "preinstalled=$PREINSTALLED"
  } >>"$GITHUB_OUTPUT"
  echo "Resolved Unity CLI $got for $platform."
}

# Picks the hashing tool up front, outside any $(...), so a missing one fails
# with a message.
SHA_TOOL=""
pick_sha_tool() {
  if command -v sha256sum >/dev/null 2>&1; then
    SHA_TOOL="sha256sum"
  elif command -v shasum >/dev/null 2>&1; then
    SHA_TOOL="shasum -a 256"
  else
    fail "Cannot verify the download: neither sha256sum nor shasum is available."
  fi
}

# Hash stdin: GNU sha256sum prefixes its line with a backslash when
# the filename needs escaping, as a Windows tool-cache path with backslashes does.
sha256_of() {
  $SHA_TOOL <"$1" | awk '{ print $1 }'
}

# The verified CLI is already on PATH: no download, no PATH change. Hashed
# again here, since another step may have replaced it since resolve.
use_preinstalled() {
  local version="$1" bin="$2" sha256="$3"
  pick_sha_tool
  [ "$(sha256_of "$bin")" = "$sha256" ] \
    || fail "The preinstalled Unity CLI at $bin changed after it was verified."
  # The path output is native, as install reports it.
  if command -v cygpath >/dev/null 2>&1; then
    bin="$(cygpath -w "$bin")"
  fi
  echo "Using the preinstalled Unity CLI $version at $bin."
  if [ "${INPUT_NON_INTERACTIVE:-true}" = "true" ]; then
    echo "UNITY_NON_INTERACTIVE=1" >>"$GITHUB_ENV"
  fi
  echo "path=$bin" >>"$GITHUB_OUTPUT"
}

install() {
  if [ -n "${RESOLVED_PREINSTALLED:-}" ]; then
    use_preinstalled "${RESOLVED_VERSION:?}" "$RESOLVED_PREINSTALLED" "${RESOLVED_SHA256:?}"
    return 0
  fi
  local version="${RESOLVED_VERSION:?}" filename="${RESOLVED_FILENAME:?}"
  local sha256="${RESOLVED_SHA256:?}" dir="${RESOLVED_DIR:?}"
  local exe="unity"
  case "$filename" in *.exe) exe="unity.exe" ;; esac
  local bin="$dir/$exe"

  pick_sha_tool
  mkdir -p "$dir"
  # The cache is writable by any job in the repo, and $dir goes on PATH: keep
  # only the binary (no symlink) and verify it, so nothing else restored there
  # can shadow a command.
  find "$dir" -mindepth 1 -maxdepth 1 ! -name "$exe" -exec rm -rf {} +
  if [ -L "$bin" ] || [ -d "$bin" ]; then rm -rf "$bin"; fi
  if [ -f "$bin" ] && [ "$(sha256_of "$bin")" = "$sha256" ]; then
    echo "Using cached Unity CLI $version."
    chmod 755 "$bin"
  else
    # A per-run name beside $dir, not in it: concurrent jobs on a shared
    # self-hosted runner never share it, and the prune above never sees it.
    local tmp
    tmp="$(mktemp "${dir}.XXXXXX")"
    echo "Downloading Unity CLI $version ($filename)..."
    if ! curl "${CURL_OPTS[@]}" "${CDN_BASE}${version}/${filename}" -o "$tmp"; then
      rm -f "$tmp"
      fail "Download failed: ${CDN_BASE}${version}/${filename}"
    fi
    local actual
    actual="$(sha256_of "$tmp")"
    if [ "$actual" != "$sha256" ]; then
      rm -f "$tmp"
      fail "SHA-256 mismatch for $filename: expected $sha256, got $actual."
    fi
    chmod 755 "$tmp"
    mv -f "$tmp" "$bin"
  fi

  # GITHUB_PATH wants the runner's native form; Git Bash on Windows hands us a
  # POSIX path otherwise.
  local path_dir="$dir"
  if command -v cygpath >/dev/null 2>&1; then
    path_dir="$(cygpath -w "$dir")"
    bin="$(cygpath -w "$bin")"
  fi
  echo "$path_dir" >>"$GITHUB_PATH"

  if [ "${INPUT_NON_INTERACTIVE:-true}" = "true" ]; then
    echo "UNITY_NON_INTERACTIVE=1" >>"$GITHUB_ENV"
  fi

  echo "path=$bin" >>"$GITHUB_OUTPUT"
  # GITHUB_ENV applies from the next step, so set it for this run too.
  UNITY_NON_INTERACTIVE=1 "$dir/$exe" --version
}

# Exits 0 when version $1 is at least $2, comparing major.minor.patch only.
version_at_least() {
  awk -v have="${1%%-*}" -v need="$2" 'BEGIN {
    split(have, h, "."); split(need, n, ".")
    for (i = 1; i <= 3; i++) {
      if (h[i] + 0 > n[i] + 0) exit 0
      if (h[i] + 0 < n[i] + 0) exit 1
    }
    exit 0
  }'
}

LICENSE_SERVER_MIN="1.2.0"
LICENSE_SERVER_RE='^https?://([A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$'
# sudo resets the environment, so the CLI's health check keeps these by name.
# Names only: a value on sudo's command line would put a proxy password in
# its log and the process list.
LICENSE_SERVER_NET_ENV=(NODE_EXTRA_CA_CERTS UNITY_PROXY unity_proxy UNITY_PROXYSERVER
  unity_proxyserver UNITY_NOPROXY unity_noproxy HTTPS_PROXY https_proxy HTTP_PROXY
  http_proxy ALL_PROXY all_proxy NO_PROXY no_proxy)

# The setting is machine-wide, so the CLI needs an administrator. Windows
# runners already run elevated; elsewhere it goes through sudo.
license_server() {
  local url="${INPUT_LICENSE_SERVER:?}" version="${RESOLVED_VERSION:?}"
  local bin="${INSTALLED_PATH:?}"
  # The URL is a command argument: allowlist it. Messages leave it out,
  # since the CLI itself masks server addresses in its output.
  [[ $url =~ $LICENSE_SERVER_RE ]] \
    || fail "Invalid license-server. Use an http or https URL such as http://licensing.example.com:8080."
  version_at_least "$version" "$LICENSE_SERVER_MIN" \
    || fail "license-server needs Unity CLI ${LICENSE_SERVER_MIN} or newer; this job installed ${version}."

  # CONFIG_PATH would redirect the write away from the machine-wide file.
  local -a run=(env -u CONFIG_PATH UNITY_NON_INTERACTIVE=1 "$bin" license server set "$url")
  if [ "${RUNNER_OS:-}" != "Windows" ] && [ "$(id -u)" != "0" ]; then
    command -v sudo >/dev/null 2>&1 \
      || fail "license-server needs root or passwordless sudo to write the machine-wide license settings."
    local keep
    keep="$(IFS=,; printf '%s' "${LICENSE_SERVER_NET_ENV[*]}")"
    run=(sudo -n "--preserve-env=$keep" "${run[@]}")
  fi
  "${run[@]}" || fail "Could not set the floating license server. Check that this runner can reach it, and that its sudo rule allows keeping environment variables (SETENV)."
}

case "${1:-}" in
  resolve) resolve ;;
  install) install ;;
  license-server) license_server ;;
  *) fail "usage: setup.sh resolve|install|license-server" ;;
esac
