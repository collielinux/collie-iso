#!/bin/bash
# Build Collie packages from mounted source (/collie-source + /collie-pkgs)
# and place the resulting .pkg.tar.zst files in the offline mirror.

set -e

offline_mirror_dir="$1"
if [[ -z $offline_mirror_dir ]]; then
  echo "Usage: build-collie-packages.sh <offline-mirror-dir>" >&2
  exit 1
fi

if [[ ! -d /collie-source ]]; then
  echo "ERROR: /collie-source not mounted (pass --local-source)" >&2
  exit 1
fi
if [[ ! -d /collie-pkgs ]]; then
  echo "ERROR: /collie-pkgs not mounted (pass --local-source)" >&2
  exit 1
fi

work_dir=/tmp/collie-pkg-build
rm -rf "$work_dir"
mkdir -p "$work_dir"

if ! id builder &>/dev/null; then
  useradd -m -s /bin/bash builder
fi
# Parallel compression for the package archives; the defaults are single-threaded.
cat > /home/builder/.makepkg.conf <<'CONF'
COMPRESSXZ=(xz -c -z -T0 -)
COMPRESSZST=(zstd -c -z -q -T0 -)
CONF
chown builder:builder /home/builder/.makepkg.conf
echo 'builder ALL=(ALL) NOPASSWD: /usr/bin/pacman' > /etc/sudoers.d/99-collie-pkg-builder
chmod 440 /etc/sudoers.d/99-collie-pkg-builder
chown builder:builder "$work_dir"

pacman -Sy --noconfirm

: "${COLLIE_RUNTIME_PACKAGE:=collie-desktop-dev}"
: "${COLLIE_SETTINGS_PACKAGE:=collie-settings-dev}"
: "${COLLIE_KEYRING_PACKAGE:=collie-keyring}"

# Only the packages that bake the source checkout are built here, and the
# keyring, whose recipe must be the one the install is tested with; the rest of
# the Collie set is published on the [collie] repo and downloaded like any
# other package.
packages=(
  "$COLLIE_KEYRING_PACKAGE"
  "$COLLIE_SETTINGS_PACKAGE"
  "$COLLIE_RUNTIME_PACKAGE"
)

# Local-source packages must replace every cached build of the same package,
# even when the checkout's generated pkgver sorts below a published build.
# Otherwise the later generic cache pruning can silently keep edge instead.
for pkg in "${packages[@]}"; do
  rm -f "$offline_mirror_dir/$pkg-"*.pkg.tar.*
done

for pkg in "${packages[@]}"; do
  echo "----------------------------------------"
  echo "Building $pkg"
  echo "----------------------------------------"
  pkg_work="$work_dir/$pkg"
  if [[ ! -d "/collie-pkgs/pkgbuilds/$pkg" ]]; then
    echo "ERROR: package source not found: /collie-pkgs/pkgbuilds/$pkg" >&2
    exit 1
  fi
  cp -a "/collie-pkgs/pkgbuilds/$pkg" "$pkg_work"
  chown -R builder:builder "$pkg_work"

  # makepkg runs --nodeps, so a recipe's depends and makedepends never
  # arrive on their own; the base image ships none of the toolchains source
  # builds need (cargo, neovim for collie-nvim's plugin bake, xkbcommon.pc
  # for smithay, and so on). Ask makepkg for both lists and install them,
  # stripping any version constraints pacman would reject on the command
  # line, and the pair built here, which may not be published yet (settings
  # provides collie-security-functions). optdepends/checkdepends stay out —
  # they're not needed to build.
  makedeps=$(su builder -c "cd '$pkg_work' && makepkg --printsrcinfo" 2>/dev/null | sed -n 's/^[[:space:]]*\(makedepends\|depends\) = //p' | tr ' ' '\n' | sed 's/[<>=].*//' |
    grep -Fxv -f <(printf '%s\n' "${packages[@]}" collie-security-functions) | sort -u || true)
  if [[ -n $makedeps ]]; then
    # shellcheck disable=SC2086
    pacman -S --needed --noconfirm $makedeps
  fi

  # The container's makepkg.conf compresses single-threaded and makes with one
  # job; use every core of the build host for both. su resets the environment,
  # so the source path is passed explicitly.
  su builder -c "
    cd '$pkg_work' &&
    PKGDEST='$work_dir' \
    COLLIE_SRC=/collie-source \
    MAKEFLAGS='-j$(nproc)' \
    makepkg --noconfirm --skippgpcheck --skipchecksums --nodeps -f
  "
done

mkdir -p "$offline_mirror_dir"
# Arch Linux ARM's makepkg.conf still produces .pkg.tar.xz, so match every
# archive extension rather than assuming zstd.
shopt -s nullglob
package_files=("$work_dir"/*.pkg.tar.*)
shopt -u nullglob
if (( ${#package_files[@]} == 0 )); then
  echo "ERROR: makepkg produced no package archives in $work_dir" >&2
  exit 1
fi
for package_file in "${package_files[@]}"; do
  [[ $package_file == *.sig ]] && continue
  destination="$offline_mirror_dir/$(basename "$package_file")"

  # A cached signature belongs to the previously downloaded or locally built
  # package. Keeping it beside a newly built package makes pacman reject the
  # otherwise valid local-source build.
  rm -f "$destination" "$destination.sig"
  mv "$package_file" "$destination"
done

echo
echo "Built Collie packages, placed in $offline_mirror_dir:"
ls "$offline_mirror_dir"/collie*.pkg.tar.* | grep -v '\.sig$' | sed 's|^|  |'
