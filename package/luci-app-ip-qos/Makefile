include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-ip-qos
PKG_VERSION:=1.0.0
PKG_RELEASE:=1

PKG_LICENSE:=MIT
PKG_MAINTAINER:=YourName <you@example.com>

GO_PKG:=ip-qosd
GO_PKG_BUILD_PKG:=ip-qosd

include $(INCLUDE_DIR)/package.mk
include $(TOPDIR)/feeds/packages/lang/golang/golang-package.mk

define Package/luci-app-ip-qos
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=LuCI support for IP Traffic Quota & QoS
  DEPENDS:=$(GO_ARCH_DEPENDS) +luci-base +nftables +tc-tiny +kmod-sched-core +kmod-ifb
  PKGARCH:=all
endef

define Package/luci-app-ip-qos/description
  OpenWrt IP traffic monitor, daily/monthly quota manager, and rate limiter (nftables + tc + Go).
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./src/* $(PKG_BUILD_DIR)/
endef

define Package/luci-app-ip-qos/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(GO_PKG_BUILD_BIN_DIR)/ip-qosd $(1)/usr/bin/ip-qosd

	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/etc/config/ip-qos $(1)/etc/config/ip-qos

	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/ip-qos $(1)/etc/init.d/ip-qos

	$(INSTALL_DIR) $(1)/usr/libexec/rpcd
	$(INSTALL_BIN) ./files/usr/libexec/rpcd/ip-qos $(1)/usr/libexec/rpcd/ip-qos

	$(INSTALL_DIR) $(1)/usr/share/rpcd/acl.d
	$(INSTALL_CONF) ./files/usr/share/rpcd/acl.d/luci-app-ip-qos.json $(1)/usr/share/rpcd/acl.d/luci-app-ip-qos.json

	$(INSTALL_DIR) $(1)/usr/share/luci/menu.d
	$(INSTALL_CONF) ./files/usr/share/luci/menu.d/luci-app-ip-qos.json $(1)/usr/share/luci/menu.d/luci-app-ip-qos.json

	$(INSTALL_DIR) $(1)/www/luci-static/resources/view/ip-qos
	$(INSTALL_DATA) ./htdocs/luci-static/resources/view/ip-qos/*.js $(1)/www/luci-static/resources/view/ip-qos/
endef

$(eval $(call GoBinPackage,luci-app-ip-qos))
$(eval $(call BuildPackage,luci-app-ip-qos))
