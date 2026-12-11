include $(TOPDIR)/rules.mk

PKG_NAME:=ipratelimit
PKG_VERSION:=1.0.0
PKG_RELEASE:=1

PKG_MAINTAINER:=OpenWrt Community
PKG_LICENSE:=GPL-2.0-or-later

include $(INCLUDE_DIR)/package.mk

define Package/ipratelimit
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Per-IP bandwidth monitor and auto/manual rate limiter
  PKGARCH:=all
  DEPENDS:=+ucode +ucode-mod-ubus +ucode-mod-uci +ucode-mod-fs +ucode-mod-uloop +ucode-mod-log +tc-tiny +kmod-sched-core +kmod-sched-cake +conntrack
endef

define Package/ipratelimit/description
  Monitors per-IPv4 LAN-to-WAN upload and download rates using nftables
  dynamic sets, automatically applies tc HTB/fq_codel rate limits when
  thresholds are continuously exceeded, and supports manual overrides,
  IP/CIDR/MAC whitelists, persistent state recovery, and ubus RPC control.
endef

define Package/ipratelimit/conffiles
/etc/config/ipratelimit
endef

define Build/Compile
	:
endef

define Package/ipratelimit/install
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/etc/config/ipratelimit $(1)/etc/config/ipratelimit
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/ipratelimit $(1)/etc/init.d/ipratelimit
	$(INSTALL_DIR) $(1)/etc/hotplug.d/firewall
	$(INSTALL_BIN) ./files/etc/hotplug.d/firewall/99-ipratelimit $(1)/etc/hotplug.d/firewall/99-ipratelimit
	$(INSTALL_DIR) $(1)/etc/ipratelimit
	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) ./files/usr/sbin/ipratelimitd $(1)/usr/sbin/ipratelimitd
	$(INSTALL_DIR) $(1)/usr/share/ipratelimit
	$(INSTALL_DATA) ./files/usr/share/ipratelimit/*.uc $(1)/usr/share/ipratelimit/
endef

$(eval $(call BuildPackage,ipratelimit))
