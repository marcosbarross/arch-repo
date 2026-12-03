# Maintainer: Marcos Barros <marcos.barros@xerlock.tech>
# Upstream: https://github.com/yuezk/GlobalProtect-openconnect

pkgname=globalprotect-openconnect
pkgver=3.7.1
pkgrel=1
pkgdesc="A GUI client for GlobalProtect VPN, based on OpenConnect, supports the SSO authentication method."
arch=('x86_64')
url="https://github.com/yuezk/GlobalProtect-openconnect"
license=('GPL-3.0-only')

makedepends=(
  'git'
  'pkgconf'
  'make'
  'autoconf'
  'automake'
  'gettext'
  'libtool'
  'patch'
  'file'
  'appmenu-gtk-module'
  'librsvg'
  'cargo'
)
depends=(
  'webkit2gtk-4.1'
  'libsecret'
  'libxml2'
  'zlib'
  'lz4'
  'gnutls'
  'libp11-kit'
  'nettle'
  'libhogweed.so'
  'gmp'
  'shared-mime-info'
  'desktop-file-utils'
  'xdg-utils'
)
optdepends=('wmctrl: for window management')

provides=('gpclient' 'gpservice' 'gpauth' 'gpgui')
conflicts=('globalprotect-openconnect-git')

install=gp.install

source=("${pkgname}::git+${url}.git#tag=v${pkgver}")
sha256sums=('SKIP')

# GCC LTO objects from native C submodules cannot be linked by Rust's LLD.
# !debug avoids generating a separate -debug package in the custom pacman repo.
options=('!strip' '!lto' '!debug')

prepare() {
  cd "${pkgname}"
  git submodule update --init --recursive

  cargo fetch --locked --target "$(rustc -vV | sed -n 's/host: //p')"
}

build() {
  cd "${pkgname}"

  # Unset makepkg CFLAGS so native C dependencies (openconnect/libxml2) build cleanly.
  unset CFLAGS

  cargo build --frozen --release
}

package() {
  cd "${pkgname}"

  DESTDIR="${pkgdir}" make install
}
