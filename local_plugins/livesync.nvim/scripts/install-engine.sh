#!/usr/bin/env bash
# Build the unmodified upstream CLI; this does not start sync or a system service.
set -euo pipefail
umask 077

release=1.0.43
revision=f00d09e91e884f8daaa7515d1ffec328946c6bc7
upstream=https://github.com/vrtmrz/obsidian-livesync.git
engine_root="${LIVESYNC_ENGINE_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/nvim/livesync.nvim/engine}"
destination="$engine_root/$release-$revision"
launcher="$engine_root/bin/livesync-cli"

if [[ "${1:-}" == --plan ]]; then
  printf 'Upstream: %s\nRevision: %s\nSource: %s\nLauncher: %s\n' "$upstream" "$revision" "$destination" "$launcher"
  printf '%s\n' 'Steps: fetch pinned revision; npm ci; build CLI workspace; check --help.'
  exit 0
fi
if [[ $# -ne 0 ]]; then
  printf '%s\n' 'Usage: install-engine.sh [--plan]' >&2
  exit 2
fi
for dependency in git node npm; do
  command -v "$dependency" >/dev/null || { printf 'Missing dependency: %s\n' "$dependency" >&2; exit 1; }
done
node -e 'const [major, minor] = process.versions.node.split(".").map(Number); if (major < 22 || (major === 22 && minor < 12)) process.exit(1)' || {
  printf '%s\n' 'Node.js 22.12 or later is required for this installer.' >&2
  exit 1
}
mkdir -p "$engine_root/bin"
work=
cleanup() {
  if [[ -n "$work" && -d "$work" ]]; then rm -rf -- "$work"; fi
}
trap cleanup EXIT
if [[ -e "$destination" ]]; then
  [[ -f "$destination/.nvim-cli-ready" ]] || {
    printf 'Incomplete installation exists; inspect it before retrying: %s\n' "$destination" >&2
    exit 1
  }
  [[ "$(git -C "$destination" rev-parse HEAD)" == "$revision" ]] || {
    printf '%s\n' 'Existing engine revision differs from the pinned version.' >&2
    exit 1
  }
else
  work=$(mktemp -d "$engine_root/.install.XXXXXXXX")
  git init -q "$work/source"
  git -C "$work/source" remote add origin "$upstream"
  git -C "$work/source" fetch --depth 1 origin "$revision"
  git -C "$work/source" checkout --detach -q FETCH_HEAD
  [[ "$(git -C "$work/source" rev-parse HEAD)" == "$revision" ]]
  (
    cd "$work/source"
    npm ci --no-audit --no-fund
    npm run build --workspace self-hosted-livesync-cli
    node src/apps/cli/dist/index.cjs --help >/dev/null
  )
  printf '%s\n' "$revision" > "$work/source/.nvim-cli-ready"
  mv -- "$work/source" "$destination"
fi
node "$destination/src/apps/cli/dist/index.cjs" --help >/dev/null
launcher_tmp=$(mktemp "$engine_root/bin/.launcher.XXXXXXXX")
{
  printf '#!/usr/bin/env bash\n'
  printf 'exec %q %q "$@"\n' "$(command -v node)" "$destination/src/apps/cli/dist/index.cjs"
} > "$launcher_tmp"
chmod 700 "$launcher_tmp"
mv -- "$launcher_tmp" "$launcher"
printf 'Installed official LiveSync CLI %s: %s\n' "$release" "$launcher"
