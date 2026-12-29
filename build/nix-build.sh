#!/usr/bin/env bash
# Nix flake build hook called by the build-nix-flake-image reusable workflow.
# Receives: $1 = output dir, $2 = version, the name of a NixOS channel build
# (e.g. "26.11.3810.c0e0185d28c3": release, commit count, nixpkgs revision).
# Must produce: $1/nixos-${version}-x86_64.qcow2
#
# Container expected: ubuntu:24.04 (glibc, so GHA Node24 binaries
# work; nixos/nix:2.21.2 is Alpine/musl and triggers
# 'exec /__e/node24/bin/node: no such file or directory'). Nix is
# installed by this script at startup via the official multi-user
# installer in --no-daemon mode.
#
# Build pipeline:
#   0. Install Nix via curl|sh (single-user mode, no daemon)
#   1. Enable flakes + kvm features in /etc/nix/nix.conf
#   2. Resolve the full nixpkgs revision of the channel build and render
#      flake.nix from flake.nix.template
#   3. nix build .#openstack       (system.build.images.openstack-slim, native image framework)
#   4. Copy result/nixos.qcow2 into the workflow's output dir, renamed.

set -euo pipefail

OUT_DIR="${1:?usage: nix-build.sh <output-dir> <version>}"
VERSION="${2:?usage: nix-build.sh <output-dir> <version>}"

CONFIG_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if [[ ! "$VERSION" =~ ^([0-9]{2}\.(05|11))\.[0-9]+\.([0-9a-f]{12})$ ]]; then
  echo "::error::version '$VERSION' is not a NixOS channel build (e.g. 26.11.3810.c0e0185d28c3)"
  exit 1
fi
RELEASE=${BASH_REMATCH[1]}
SHORT_REV=${BASH_REMATCH[3]}

echo "[nix-build] out_dir=$OUT_DIR version=$VERSION"
echo "[nix-build] config_dir=$CONFIG_DIR"

# --- Install Nix (single-user, no daemon) ---------------------------
# Pre-create /etc/nix/nix.conf BEFORE running the installer:
# - `build-users-group = ` (empty) so the installer doesn't fail on
#   the missing `nixbld` group (group + 32 users only get created in
#   multi-user/daemon mode, which we can't use in a container without
#   systemd).
# - flakes + nix-command experimental features so we can use them
#   immediately (nix.conf entries persist across the install).
# - system-features = kvm so make-disk-image can run its build VM
#   (KVM is exposed by the privileged build container).
# The installer otherwise refuses-to-install-as-root unless it sees
# the nixbld group already.
mkdir -p /etc/nix
cat > /etc/nix/nix.conf <<'EOF'
build-users-group =
experimental-features = nix-command flakes
system-features = kvm
sandbox = false
EOF

if ! command -v nix >/dev/null 2>&1; then
  echo "[nix-build] installing Nix..."
  sh <(curl -fsSL https://nixos.org/nix/install) --no-daemon --yes
fi
# Sourcing /root/.nix-profile/etc/profile.d/nix.sh sometimes doesn't
# propagate PATH correctly under bash --noprofile (the script uses
# `export PATH=...:$PATH` in a subshell context). Add Nix's bin
# directories to PATH explicitly to cover both single-user
# (~/.nix-profile/bin) and root single-user
# (/nix/var/nix/profiles/default/bin) layouts.
export PATH="/root/.nix-profile/bin:/nix/var/nix/profiles/default/bin:$PATH"
echo "[nix-build] nix version: $(nix --version)"

# --- Render flake.nix from template -----------------------------------
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cp "$CONFIG_DIR/config.nix" \
   "$CONFIG_DIR/openstack-slim.nix" \
   "$work/"

rev=$(curl -fsSL --retry 3 \
  "https://releases.nixos.org/nixos/${RELEASE}/nixos-${VERSION}/git-revision" | tr -d '[:space:]')
if [[ ! "$rev" =~ ^[0-9a-f]{40}$ || "${rev:0:12}" != "$SHORT_REV" ]]; then
  echo "::error::revision '$rev' published for nixos-${VERSION} does not match $SHORT_REV"
  exit 1
fi
echo "[nix-build] nixpkgs revision: $rev"

sed -e "s/@NIXPKGS_REV@/${rev}/" -e "s/@RELEASE@/${RELEASE}/" \
  "$CONFIG_DIR/flake.nix.template" > "$work/flake.nix"
echo "[nix-build] rendered flake.nix:"
sed -n '1,30p' "$work/flake.nix"

# --- Build the flake's `openstack` package ----------------------------
cd "$work"
echo "[nix-build] running: nix build .#openstack"
nix build .#openstack

# --- Copy the produced qcow2 to the output dir ------------------------
mkdir -p "$OUT_DIR"
final="${OUT_DIR}/nixos-${VERSION}-x86_64.qcow2"

# make-disk-image emits a single .qcow2 in the result/ symlink dir,
# named after image.baseName. Copy out (don't move; result/ is a
# read-only Nix store path) and resolve symlinks to a regular file.
src=$(find -L result -maxdepth 2 -type f -name '*.qcow2' | head -1)
if [[ -z "$src" ]]; then
  echo "::error::no .qcow2 found under result/, flake build may have produced an unexpected layout"
  ls -la result/ || true
  exit 1
fi

cp -L "$src" "$final"
echo "[nix-build] produced $final"
ls -lh "$final"
