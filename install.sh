#!/usr/bin/env bash
# Per-user upgradeable installation of Pi (managed install, supports `pi update`)
# and Oh My Pi (official signed binary, supports `omp update`).
# No administrator/sudo account is required.
set -euo pipefail

SETUP_VERSION=v0.4.0
PI_PACKAGE='@earendil-works/pi-coding-agent'
PI_INSTALLER_API_BASE="${PI_INSTALLER_API_BASE:-https://pi.dev/api/installer/releases}"
PI_INSTALLER_API_BASE="${PI_INSTALLER_API_BASE%/}"
OMP_INSTALL_URL="${OMP_INSTALL_URL:-https://omp.sh/install}"
NODE_DIST_BASE="${NODE_DIST_BASE:-https://nodejs.org/dist/latest-v22.x}"
NODE_DIST_BASE="${NODE_DIST_BASE%/}"

platform() {
  case "${1:-$(uname -s)}" in Linux) os=linux; upstream_os=linux ;; Darwin) os=macos; upstream_os=darwin ;; *) echo 'Use install.ps1 on Windows; unsupported Unix platform.' >&2; return 1 ;; esac
  case "${2:-$(uname -m)}" in x86_64|amd64) arch=x64 ;; aarch64|arm64) arch=arm64 ;; *) echo 'Only x86_64 and ARM64 are supported.' >&2; return 1 ;; esac
  if [[ -z "${2:-}" && "$os" == macos && "$arch" == x64 ]] && [[ "$(sysctl -in hw.optional.arm64 2>/dev/null || /usr/sbin/sysctl -in hw.optional.arm64 2>/dev/null || true)" == 1 ]]; then
    arch=arm64
  fi
}
download() { curl --fail --silent --show-error --location --retry 3 --proto '=https' --tlsv1.2 "$1" -o "$2"; }
verify() {
  local file=$1 manifest=$2 name=$3 expected actual
  expected=$(awk -v name="$name" '$2 == name || $2 == "*" name { print $1 }' "$manifest")
  [[ "$expected" =~ ^[a-fA-F0-9]{64}$ ]] || { echo "Missing/invalid checksum: $name" >&2; return 1; }
  if command -v sha256sum >/dev/null; then actual=$(sha256sum "$file"); else actual=$(shasum -a 256 "$file"); fi
  [[ "${actual%% *}" == "$expected" ]] || { echo "Checksum mismatch: $name" >&2; return 1; }
}
sq() { local v=${1//\'/\'\\\'\'}; printf "'%s'" "$v"; }

node_version_ge_22_19() {
  local raw=${1#v} core major='' minor=''
  core=${raw%%[!0-9.]*}
  [[ -n "$core" ]] || return 1
  IFS=. read -r major minor _ <<< "$core"
  [[ "$major" =~ ^[0-9]+$ && "${minor:-0}" =~ ^[0-9]+$ ]] || return 1
  minor=${minor:-0}
  (( 10#$major > 22 || (10#$major == 22 && 10#$minor >= 19) ))
}

node_standalone_base_dir() {
  if [[ -n "${XDG_DATA_HOME:-}" ]]; then
    printf '%s/pi-node' "$XDG_DATA_HOME"
  else
    printf '%s/.local/share/pi-node' "$HOME"
  fi
}

ensure_node_for_pi() {
  local scratch=$1
  local standalone_bin ver
  standalone_bin="$(node_standalone_base_dir)/current/bin"
  if [[ -x "$standalone_bin/node" && -x "$standalone_bin/npm" ]]; then
    ver=$("$standalone_bin/node" -v 2>/dev/null || true)
    if node_version_ge_22_19 "$ver"; then
      export PATH="$standalone_bin:$PATH"
      return 0
    fi
  fi
  if command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
    ver=$(node -v 2>/dev/null || true)
    if node_version_ge_22_19 "$ver"; then
      return 0
    fi
  fi
  if [[ "$os" == linux ]] && { ls /lib/ld-musl-*.so.1 >/dev/null 2>&1; }; then
    echo 'Node.js 22.19.0+ and npm are required on musl/Alpine Linux; install them with apk first.' >&2
    return 1
  fi
  echo "Installing standalone Node.js 22 for Pi's managed install (no sudo required)..."
  local shasums="$scratch/node-SHASUMS256.txt" suffix node_file node_base node_dir
  download "$NODE_DIST_BASE/SHASUMS256.txt" "$shasums"
  suffix="-${upstream_os}-${arch}.tar.gz"
  node_file=$(awk -v suffix="$suffix" 'index($2, "node-v") == 1 && length($2) >= length(suffix) && substr($2, length($2) - length(suffix) + 1) == suffix { print $2; exit }' "$shasums")
  [[ -n "$node_file" ]] || { echo "No standalone Node.js archive found for ${upstream_os}-${arch}." >&2; return 1; }
  download "$NODE_DIST_BASE/$node_file" "$scratch/$node_file"
  verify "$scratch/$node_file" "$shasums" "$node_file"
  node_base=$(node_standalone_base_dir)
  node_dir="$node_base/${node_file%.tar.gz}"
  mkdir -p -- "$node_base"
  rm -rf -- "$node_dir"
  tar xzf "$scratch/$node_file" -C "$node_base"
  [[ -x "$node_dir/bin/node" && -x "$node_dir/bin/npm" ]] || { echo 'Extracted Node.js archive is missing node/npm.' >&2; return 1; }
  ln -sfn -- "$node_dir" "$node_base/current"
  export PATH="$node_base/current/bin:$PATH"
}

# Remove files left by earlier installers (standalone Pi binary, private Node, DCG, bang-guard).
# Session data under the agent directories and managed Pi releases are never deleted.
remove_managed() {
  local file=$1 marker=$2 first_line=''
  [[ -f "$file" && ! -L "$file" ]] || return 0
  IFS= read -r first_line < "$file" || true
  # A prefix matches the full managed header, including DCG's longer generated line.
  if [[ "$first_line" == "$marker"* ]]; then rm -f -- "$file"; echo "Removed $file"
  else echo "Left custom file in place: $file" >&2; fi
}
cleanup_legacy() {
  local bin_dir=$1 data_dir=$2 pi_dir=$3 omp_dir=$4 path
  for path in "$bin_dir/omp" "$bin_dir/dcg" "$bin_dir/pi"; do
    if [[ -e "$path" || -L "$path" ]]; then rm -f -- "$path"; echo "Removed $path"; fi
  done
  for path in "$data_dir/pi" "$data_dir"/pi-v*; do
    [[ -d "$path" ]] && { rm -rf -- "$path"; echo "Removed $path"; }
  done
  for path in "$data_dir/node" "$data_dir/npm"; do
    if [[ -e "$path" || -L "$path" ]]; then rm -rf -- "$path"; echo "Removed $path"; fi
  done
  remove_managed "$pi_dir/extensions/dcg-pi.ts" '// pi-omp-setup: managed dcg extension'
  remove_managed "$omp_dir/extensions/dcg-guard.ts" '// dcg-omp-extension:'
  remove_managed "$pi_dir/extensions/bang-guard.ts" '// bang-guard: managed extension'
  remove_managed "$omp_dir/extensions/bang-guard.ts" '// bang-guard: managed extension'
  return 0
}

write_managed_pi_marker() {
  local managed_root=$1 entrypoint_type=$2 entrypoint_path=$3
  local tmp="$managed_root/managed-install.json.tmp.$$"
  node - "$tmp" "$entrypoint_type" "$entrypoint_path" <<'NODE'
const fs = require("node:fs");
const [, , outPath, entryType, entryPath] = process.argv;
fs.writeFileSync(
  outPath,
  `${JSON.stringify(
    {
      kind: "pi-managed-install",
      schemaVersion: 1,
      layout: "releases-v1",
      entrypoint: { type: entryType, path: entryPath },
    },
    null,
    2,
  )}\n`,
);
NODE
  mv -f -- "$tmp" "$managed_root/managed-install.json"
}

write_managed_pi_launcher() {
  local pi_dir=$1
  local launcher_dir="$pi_dir/bin"
  local launcher="$launcher_dir/pi"
  local tmp="$launcher.tmp.$$"
  if [[ -e "$launcher" && ! -f "$launcher" ]]; then
    echo "Refusing to overwrite non-file launcher: $launcher" >&2
    return 1
  fi
  mkdir -p -- "$launcher_dir"
  cat > "$tmp" <<'EOF'
#!/bin/sh
case "$0" in
  */*) pi_launcher="$0" ;;
  *) pi_launcher=$(command -v "$0") || exit 127 ;;
esac
while [ -L "$pi_launcher" ]; do
  pi_link=$(readlink "$pi_launcher") || exit 1
  case "$pi_link" in
    /*) pi_launcher="$pi_link" ;;
    *) pi_launcher=${pi_launcher%/*}/$pi_link ;;
  esac
done
pi_bin_dir=${pi_launcher%/*}
pi_agent_dir=${pi_bin_dir%/*}
pi_current_file=$pi_agent_dir/install/current-version
if ! IFS= read -r pi_current_version < "$pi_current_file"; then
  printf 'Could not read managed Pi version from %s.\n' "$pi_current_file" >&2
  exit 1
fi
case "$pi_current_version" in
  ""|.|..|*[!0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._+-]*)
    printf 'Managed Pi version file is invalid: %s\n' "$pi_current_file" >&2
    exit 1
    ;;
esac
pi_release_dir=$pi_agent_dir/install/releases/$pi_current_version
pi_release_bin=$pi_release_dir/node_modules/.bin/pi
if [ ! -x "$pi_release_bin" ]; then
  printf 'Managed Pi executable is missing: %s\n' "$pi_release_bin" >&2
  exit 1
fi
# Node.js installed by the Pi installer is not added to shell profiles, so put
# it on PATH for pi's shebang and for child processes (npm in `pi update`).
pi_node_bin=${XDG_DATA_HOME:-$HOME/.local/share}/pi-node/current/bin
if [ -x "$pi_node_bin/node" ]; then
  PATH=$pi_node_bin:$PATH
  export PATH
fi
PI_MANAGED_INSTALL_ROOT=$pi_agent_dir/install
export PI_MANAGED_INSTALL_ROOT
exec "$pi_release_bin" "$@"
EOF
  chmod 755 "$tmp"
  mv -f -- "$tmp" "$launcher"
}

validate_managed_pi_artifacts() {
  local pkg_json=$1 pkg_lock=$2 version=$3
  node - "$pkg_json" "$pkg_lock" "$PI_PACKAGE" "$version" <<'NODE'
const fs = require("node:fs");
const [, , pkgPath, lockPath, piPackage, version] = process.argv;
const pkg = JSON.parse(fs.readFileSync(pkgPath, "utf8"));
const lock = JSON.parse(fs.readFileSync(lockPath, "utf8"));
const root = lock.packages?.[""];
const entry = lock.packages?.[`node_modules/${piPackage}`];
if (pkg.version !== version || pkg.dependencies?.[piPackage] !== version) {
  throw new Error(`managed installer package.json must describe ${piPackage}@${version}`);
}
if (lock.lockfileVersion !== 3) {
  throw new Error("managed installer package-lock.json must use lockfileVersion 3");
}
if (lock.version !== version || root?.version !== version || root?.dependencies?.[piPackage] !== version) {
  throw new Error(`managed installer package-lock.json root must describe ${piPackage}@${version}`);
}
if (entry?.version !== version) {
  throw new Error(`managed installer package-lock.json does not include ${piPackage}@${version}`);
}
NODE
}

install_pi_managed() {
  local bin_dir=$1 pi_dir=$2 scratch=$3
  ensure_node_for_pi "$scratch"
  local managed_root="$pi_dir/install"
  local staging_root="$managed_root/staging"
  local releases_root="$managed_root/releases"
  mkdir -p -- "$staging_root" "$releases_root" "$bin_dir"
  local stage_dir="$staging_root/install-$$-$(date +%s)"
  rm -rf -- "$stage_dir"
  mkdir -p -- "$stage_dir"

  echo 'Downloading Pi managed release metadata...'
  download "$PI_INSTALLER_API_BASE/latest" "$stage_dir/metadata.json"
  local version
  version=$(node - "$stage_dir/metadata.json" <<'NODE'
const fs = require("node:fs");
const meta = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
if (!/^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/.test(meta.version ?? "")) {
  throw new Error("Invalid managed Pi release version");
}
console.log(meta.version);
NODE
  )
  echo "Installing Pi $version (managed, upgradeable via \`pi update\`)..."
  download "$PI_INSTALLER_API_BASE/$version/package.json" "$stage_dir/package.json"
  download "$PI_INSTALLER_API_BASE/$version/package-lock.json" "$stage_dir/package-lock.json"
  validate_managed_pi_artifacts "$stage_dir/package.json" "$stage_dir/package-lock.json" "$version"

  if ! (cd "$stage_dir" && npm ci --ignore-scripts --min-release-age=0 --omit=dev --include=optional --no-fund --no-audit --loglevel=error --progress=false); then
    rm -rf -- "$stage_dir"
    return 1
  fi
  local staged_bin="$stage_dir/node_modules/.bin/pi"
  [[ -x "$staged_bin" ]] || { rm -rf -- "$stage_dir"; echo 'Managed Pi executable was not created by npm ci.' >&2; return 1; }
  local reported
  reported=$("$staged_bin" --version)
  if [[ "$reported" != "$version" ]]; then
    rm -rf -- "$stage_dir"
    echo "Managed Pi smoke test returned $reported; expected $version." >&2
    return 1
  fi

  local release_dir="$releases_root/$version"
  if [[ -d "$release_dir" ]]; then
    rm -rf -- "$stage_dir"
  else
    mv -- "$stage_dir" "$release_dir"
  fi

  local entrypoint_type=symlink
  if [[ "$bin_dir" == "$pi_dir/bin" ]]; then
    entrypoint_type=script
  fi
  write_managed_pi_marker "$managed_root" "$entrypoint_type" "$bin_dir/pi"
  write_managed_pi_launcher "$pi_dir"
  if [[ "$bin_dir" != "$pi_dir/bin" ]]; then
    ln -sfn -- "$pi_dir/bin/pi" "$bin_dir/pi"
  fi
  local current_tmp="$managed_root/current-version.tmp.$$"
  printf '%s\n' "$version" > "$current_tmp"
  mv -f -- "$current_tmp" "$managed_root/current-version"

  # Prune older unused managed releases.
  local entry
  for entry in "$releases_root"/*; do
    [[ -d "$entry" ]] || continue
    [[ "$(basename "$entry")" == "$version" ]] && continue
    rm -rf -- "$entry" 2>/dev/null || true
  done
  hash -r 2>/dev/null || true
}

install_omp_official() {
  local bin_dir=$1 scratch=$2
  echo 'Installing Oh My Pi (official signed binary, upgradeable via `omp update`)...'
  download "$OMP_INSTALL_URL" "$scratch/omp-install.sh"
  PI_INSTALL_DIR="$bin_dir" sh "$scratch/omp-install.sh" --binary
  [[ -x "$bin_dir/omp" ]] || { echo "Oh My Pi installer did not produce $bin_dir/omp." >&2; return 1; }
}

update_clients() {
  local bin_dir=$1 data_dir=$2 pi_dir=$3 scratch=$4
  if [[ -d "$data_dir/pi" ]]; then
    rm -rf -- "$data_dir/pi"
    echo "Removed legacy $data_dir/pi"
  fi
  if [[ -f "$pi_dir/install/managed-install.json" && -x "$bin_dir/pi" && -x "$pi_dir/bin/pi" ]]; then
    echo 'Updating Pi via `pi update`...'
    "$bin_dir/pi" update
  else
    echo 'Migrating Pi to a managed install so `pi update` works natively...'
    if [[ -e "$bin_dir/pi" || -L "$bin_dir/pi" ]]; then rm -f -- "$bin_dir/pi"; fi
    install_pi_managed "$bin_dir" "$pi_dir" "$scratch"
  fi
  if [[ -x "$bin_dir/omp" ]]; then
    echo 'Updating Oh My Pi via `omp update`...'
    if ! "$bin_dir/omp" update; then
      echo 'Self-update failed; reinstalling Oh My Pi from the official installer...' >&2
      install_omp_official "$bin_dir" "$scratch"
    fi
  else
    install_omp_official "$bin_dir" "$scratch"
  fi
}

install_updater() {
  local bin_dir=$1 data_dir=$2 pi_dir=$3 omp_dir=$4
  local url="https://raw.githubusercontent.com/hotschmoe/pi-omp-setup/${SETUP_VERSION}/install.sh"
  cat > "$bin_dir/pi-omp-update" <<EOF
#!/bin/sh
set -eu
if [ \$# -eq 0 ] && [ -f $(sq "$pi_dir/install/managed-install.json") ] && [ -x $(sq "$bin_dir/pi") ] && [ -x $(sq "$bin_dir/omp") ]; then
  $(sq "$bin_dir/pi") update
  $(sq "$bin_dir/omp") update
  exit 0
fi
tmp=\$(mktemp)
trap 'rm -f "\$tmp"' EXIT
curl --fail --silent --show-error --location --retry 3 --proto '=https' --tlsv1.2 $(sq "$url") -o "\$tmp"
exec bash "\$tmp" --update --bin-dir $(sq "$bin_dir") --data-dir $(sq "$data_dir") --pi-dir $(sq "$pi_dir") --omp-dir $(sq "$omp_dir") "\$@"
EOF
  chmod 755 "$bin_dir/pi-omp-update"
}

json_string() {
  local key=$1 file=$2 line
  [[ -f "$file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ \"${key}\"[[:space:]]*:[[:space:]]*\"([^\"]*)\" ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
      return 0
    fi
  done < "$file"
  return 1
}
probe_client() {
  local name=$1 out err pid start now
  shift
  out=$(mktemp)
  err=$(mktemp)
  "$@" </dev/null >"$out" 2>"$err" &
  pid=$!
  start=$(date +%s)
  while kill -0 "$pid" 2>/dev/null; do
    now=$(date +%s)
    if (( now - start >= 180 )); then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      printf '%s probe timed out.\n' "$name" >&2
      cat "$err" >&2 || true
      rm -f -- "$out" "$err"
      return 1
    fi
    sleep 1
  done
  if ! wait "$pid"; then
    printf '%s probe failed.\n' "$name" >&2
    cat "$err" >&2 || true
    rm -f -- "$out" "$err"
    return 1
  fi
  if ! grep -q '[^[:space:]]' "$out"; then
    printf '%s returned an empty response.\n' "$name" >&2
    cat "$err" >&2 || true
    rm -f -- "$out" "$err"
    return 1
  fi
  rm -f -- "$out" "$err"
  printf '%s responded.\n' "$name"
}
probe_models() {
  local bin_dir=$1 pi_dir=$2 provider model work status=0
  provider=$(json_string defaultProvider "$pi_dir/settings.json" || true)
  model=$(json_string defaultModel "$pi_dir/settings.json" || true)
  [[ -n "$provider" && -n "$model" ]] || { echo 'Model settings are missing; cannot probe.' >&2; return 1; }
  [[ -x "$bin_dir/pi" && -x "$bin_dir/omp" ]] || { echo 'pi and omp must be installed before the probe.' >&2; return 1; }
  work=$(mktemp -d)
  (
    cd "$work"
    PI_CODING_AGENT_DIR="$pi_dir" probe_client pi "$bin_dir/pi" --no-extensions --no-skills --no-tools --no-session --no-approve --provider "$provider" --model "$model" -p 'Reply with the single word OK.'
    probe_client omp "$bin_dir/omp" --no-extensions --no-skills --no-tools --no-session --model "$provider/$model" -p 'Reply with the single word OK.'
  ) || status=$?
  rm -rf -- "$work"
  return "$status"
}
add_path_file() {
  local profile=$1 directory=$2 quoted line existing
  if [[ -L "$profile" ]]; then
    printf 'Skipping symlinked shell profile: %s; add %s to PATH manually.\n' "$profile" "$directory" >&2
    return
  fi
  # POSIX single quoting also handles spaces, apostrophes, dollars and backticks.
  quoted=${directory//\'/\'\\\'\'}
  line="export PATH='$quoted':\"\$PATH\" # pi-omp-setup"
  if [[ -e "$profile" ]]; then
    [[ -f "$profile" ]] || { printf 'Skipping non-file profile: %s\n' "$profile" >&2; return; }
    while IFS= read -r existing || [[ -n "$existing" ]]; do
      [[ "$existing" != "$line" ]] || return 0
    done < "$profile"
  fi
  # Append only; every pre-existing byte is retained, even without a final LF.
  printf '\n# pi-omp-setup user commands\n%s\n' "$line" >> "$profile"
}
main() {
  local bin_dir="$HOME/.local/bin" data_dir="$HOME/.local/share/pi-omp-setup" pi_dir="$HOME/.pi/agent" omp_dir="$HOME/.omp/agent"
  local configure_only=0 plan=0 update=0 skip_probe=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --bin-dir|--data-dir|--pi-dir|--omp-dir)
        [[ $# -ge 2 && -n "$2" ]] || { echo "Missing value for $1" >&2; return 2; }
        case "$1" in --bin-dir) bin_dir=$2 ;; --data-dir) data_dir=$2 ;; --pi-dir) pi_dir=$2 ;; --omp-dir) omp_dir=$2 ;; esac; shift 2 ;;
      --configure-only) configure_only=1; shift ;;
      --update) update=1; shift ;;
      --skip-probe) skip_probe=1; shift ;;
      --plan) plan=1; shift ;;
      --help|-h) echo 'Usage: bash install.sh [--configure-only | --update] [--skip-probe] [--bin-dir DIR] [--data-dir DIR] [--pi-dir DIR] [--omp-dir DIR] [--plan]'; return ;;
      *) echo "Unknown option: $1" >&2; return 2 ;;
    esac
  done
  if [[ "$configure_only" == 1 && "$update" == 1 ]]; then echo 'Use either --configure-only or --update.' >&2; return 2; fi
  local directory
  for directory in "$bin_dir" "$data_dir" "$pi_dir" "$omp_dir"; do
    [[ "$directory" == /* ]] || { echo "Use an absolute directory path: $directory" >&2; return 2; }
  done
  local os upstream_os arch
  platform
  local helper_asset="pi-omp-setup-$os-$arch"
  if [[ "$plan" == 1 ]]; then
    printf '%s\n' "pi-managed:$PI_PACKAGE" "omp-official:omp.sh" "$helper_asset"
    return
  fi
  command -v curl >/dev/null || { echo 'Install curl using your OS package manager first.' >&2; return 1; }
  command -v tar >/dev/null || { echo 'tar is required.' >&2; return 1; }
  command -v sha256sum >/dev/null || command -v shasum >/dev/null || { echo 'sha256sum or shasum is required.' >&2; return 1; }
  setup_scratch=$(mktemp -d "${TMPDIR:-/tmp}/pi-omp-setup.XXXXXXXX")
  trap 'rm -rf -- "$setup_scratch"' EXIT
  local scratch=$setup_scratch base
  mkdir -p -- "$bin_dir" "$data_dir"
  if [[ "$configure_only" == 0 ]]; then
    if [[ "$update" == 1 ]]; then
      update_clients "$bin_dir" "$data_dir" "$pi_dir" "$scratch"
    else
      cleanup_legacy "$bin_dir" "$data_dir" "$pi_dir" "$omp_dir"
      install_pi_managed "$bin_dir" "$pi_dir" "$scratch"
      install_omp_official "$bin_dir" "$scratch"
    fi
    install_updater "$bin_dir" "$data_dir" "$pi_dir" "$omp_dir"
  fi
  if [[ "$update" == 0 ]]; then
    base=https://github.com/hotschmoe/pi-omp-setup/releases/download/$SETUP_VERSION
    download "$base/$helper_asset" "$scratch/$helper_asset"
    download "$base/config.enc.json" "$scratch/config.enc.json"
    download "$base/SHA256SUMS" "$scratch/setup.sha256"
    verify "$scratch/$helper_asset" "$scratch/setup.sha256" "$helper_asset"
    verify "$scratch/config.enc.json" "$scratch/setup.sha256" config.enc.json
    install -m 755 "$scratch/$helper_asset" "$bin_dir/pi-omp-setup"
    "$bin_dir/pi-omp-setup" configure --bundle "$scratch/config.enc.json" --pi-dir "$pi_dir" --omp-dir "$omp_dir"
    export PATH="$bin_dir:$PATH"
    add_path_file "$HOME/.profile" "$bin_dir"
    case "${SHELL:-}" in
      */zsh) add_path_file "$HOME/.zshrc" "$bin_dir" ;;
      */bash|'')
        add_path_file "$HOME/.bashrc" "$bin_dir"
        if [[ "$os" == macos && -f "$HOME/.bash_profile" ]]; then
          add_path_file "$HOME/.bash_profile" "$bin_dir"
        fi
        ;;
    esac
  fi
  if [[ "$skip_probe" == 0 ]]; then probe_models "$bin_dir" "$pi_dir"; fi
  if [[ "$update" == 1 ]]; then
    printf '\nUpdated. You can also update individually anytime with: pi update / omp update\n'
  else
    printf '\nInstalled. Launch %s/pi or %s/omp.\n' "$bin_dir" "$bin_dir"
    printf 'Update anytime with: pi update, omp update, or pi-omp-update\n'
    printf 'Open a new terminal to use them from PATH.\n'
  fi
}
if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]:-}" == "$0" ]]; then main "$@"; fi
