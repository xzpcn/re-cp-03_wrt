# SPDX-License-Identifier: GPL-2.0-only
#
# honk - eBPF transparent proxy engine (dae-compatible)
#
# Single standard: the official upstream source
#   https://github.com/daeuniverse/honk
# No third-party honk forks are involved: this repository owns the Makefile,
# the build script and the packaging, and the source is pinned by commit
# below. The runtime layout matches the official OpenWrt integration from
# https://github.com/daeuniverse/openwrt-packages (honk/files/honk.init,
# files/honk.config, files/config.dae, files/honk.uci-defaults), so the
# official luci-app-honk page (imported by this recipe) drives it as-is.
#
# The toolchain (zig / bpf-linker / cmake / cargo-zigbuild) is provisioned by
# wrt_core/recipes/honk/prepare_honk.sh into staging_dir/host/honk-toolchain/bin
# before make runs.

include $(TOPDIR)/rules.mk

PKG_NAME:=honk
PKG_VERSION:=2026.11.28
PKG_RELEASE:=1

PKG_SOURCE_PROTO:=git
PKG_SOURCE_URL:=https://github.com/daeuniverse/honk.git
PKG_SOURCE_VERSION:=4b5703e3f85ac8382e93e6b46dceba6f4407d5f5
PKG_MIRROR_HASH:=skip

PKG_LICENSE:=GPL-3.0-only
PKG_LICENSE_FILES:=LICENSE

HONK_RUST_ARCH_DEPENDS:=@(aarch64||x86_64)
HONK_TOOLCHAIN_BIN:=$(STAGING_DIR_HOST)/honk-toolchain/bin
# prepare_honk.sh records the absolute doona dir it fetched (native-ui embeds
# doona + doona-lite as the built-in panel, exactly like upstream CI).
HONK_DOONA_DIR:=$(shell cat $(STAGING_DIR_HOST)/honk-toolchain/doona-path 2>/dev/null)

include $(INCLUDE_DIR)/package.mk

define Package/honk
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=Web Servers/Proxies
  TITLE:=honk - eBPF transparent proxy engine (dae-compatible)
  URL:=https://github.com/daeuniverse/honk
  DEPENDS:=$(HONK_RUST_ARCH_DEPENDS) \
	+ca-bundle \
	+kmod-sched-core +kmod-sched-bpf +kmod-veth +kmod-nft-queue \
	+kmod-nft-core +kmod-nfnetlink-queue +kmod-nf-conntrack \
	+v2ray-geoip +v2ray-geosite
endef

define Package/honk/description
  honk is an eBPF-based transparent proxy core with native API and
  dae-compatible syntax, built from the official upstream source at the pinned
  commit. Requires Linux 6.12+, a kernel with the official option set (enabled
  by this recipe's config) and BTF (CONFIG_DEBUG_INFO_BTF).

  The native-ui feature is enabled: honk embeds the official doona and
  doona-lite dashboard, served by honk itself.

  The package ships the official skeleton /etc/honk/config.dae and starts
  disabled at boot; enable it from LuCI (Services -> honk) or with
  "uci set honk.config.enabled=1 && uci commit honk && /etc/init.d/honk start".
endef

define Package/honk/conffiles
/etc/config/honk
/etc/honk/config.dae
endef

# apk replaces a conffile the user never edited with the packaged one, which
# has no option enabled, so the boot setting is saved here for
# files/honk.uci-defaults (same contract as the official package).
define Package/honk/preinst
#!/bin/sh
[ -z "$${IPKG_INSTROOT}" ] || exit 0
enabled="$$(uci -q get honk.config.enabled)"
[ -z "$$enabled" ] || echo "$$enabled" > /tmp/honk-autostart
exit 0
endef

define Package/honk/postinst
#!/bin/sh
[ -z "$${IPKG_INSTROOT}" ] || exit 0
case "$$(uci -q get honk.config.enabled)" in
1|on|true|yes|enabled) /etc/init.d/honk restart ;;
esac
exit 0
endef

# OpenWrt downloads + unpacks the pinned commit into $(PKG_BUILD_DIR); the
# script only compiles it, so DL_DIR caching keeps working.
define Build/Compile
	CMAKE="$(HONK_TOOLCHAIN_BIN)/cmake" \
	HONK_TOOLCHAIN_BIN="$(HONK_TOOLCHAIN_BIN)" \
	HONK_DOONA_DIR="$(HONK_DOONA_DIR)" \
	PATH="$(HONK_TOOLCHAIN_BIN):$(PATH)" \
		"$(CURDIR)/build_honk_core.sh" --if-needed "$(ARCH)" \
			"$(PKG_BUILD_DIR)/honk-core.out" "$(PKG_BUILD_DIR)"
endef

define Package/honk/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/honk-core.out $(1)/usr/bin/honk-core
	$(INSTALL_DIR) $(1)/usr/share/licenses/honk
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/LICENSE $(1)/usr/share/licenses/honk/LICENSE
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/honk.init $(1)/etc/init.d/honk
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/honk.config $(1)/etc/config/honk
	$(INSTALL_DIR) $(1)/etc/uci-defaults
	$(INSTALL_BIN) ./files/honk.uci-defaults $(1)/etc/uci-defaults/90-honk-autostart
	$(INSTALL_DIR) $(1)/etc/honk
	$(INSTALL_CONF) ./files/config.dae $(1)/etc/honk/config.dae
	$(INSTALL_DIR) $(1)/lib/upgrade/keep.d
	printf '%s\n' '/etc/honk/data/' > $(1)/lib/upgrade/keep.d/honk
	# v2ray-geoip/geosite install under /usr/share/v2ray; honk's find_dat
	# looks in /usr/share/honk first.
	$(INSTALL_DIR) $(1)/usr/share/honk
	$(LN) ../v2ray/geoip.dat $(1)/usr/share/honk/geoip.dat
	$(LN) ../v2ray/geosite.dat $(1)/usr/share/honk/geosite.dat
endef

$(eval $(call BuildPackage,honk))
