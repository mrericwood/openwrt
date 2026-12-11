include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-ipratelimit
PKG_VERSION:=1.0.0
PKG_RELEASE:=1

PKG_MAINTAINER:=OpenWrt LuCI community
PKG_LICENSE:=GPL-2.0-or-later

include $(INCLUDE_DIR)/package.mk

define Package/luci-app-ipratelimit
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=LuCI support for IP Rate Limit (ipratelimit)
  DEPENDS:=+luci-base +ipratelimit
  PKGARCH:=all
endef

define Package/luci-app-ipratelimit/description
  LuCI web interface for per-IP bandwidth monitoring, auto/manual rate
  limiting, whitelist management, and historical event logs.
endef

define Build/Compile
	:
endef

define Package/luci-app-ipratelimit/install
	$(INSTALL_DIR) $(1)/usr/share/luci/menu.d
	$(INSTALL_DATA) ./files/usr/share/luci/menu.d/luci-app-ipratelimit.json $(1)/usr/share/luci/menu.d/luci-app-ipratelimit.json
	$(INSTALL_DIR) $(1)/usr/share/rpcd/acl.d
	$(INSTALL_DATA) ./files/usr/share/rpcd/acl.d/luci-app-ipratelimit.json $(1)/usr/share/rpcd/acl.d/luci-app-ipratelimit.json
	$(INSTALL_DIR) $(1)/www/luci-static/resources/view/ipratelimit
	$(INSTALL_DATA) ./files/www/luci-static/resources/view/ipratelimit/*.js $(1)/www/luci-static/resources/view/ipratelimit/
endef

define Package/luci-app-ipratelimit/postinst
[ -n "$${IPKG_INSTROOT}" ] || {
	rm -f /tmp/luci-indexcache.*
	rm -rf /tmp/luci-modulecache/
	/etc/init.d/rpcd reload 2>/dev/null
	exit 0
}
endef

$(eval $(call BuildPackage,luci-app-ipratelimit))
