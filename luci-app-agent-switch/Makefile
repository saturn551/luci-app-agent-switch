include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-agent-switch
PKG_VERSION:=0.1.0
PKG_RELEASE:=1
PKG_LICENSE:=Apache-2.0
PKG_MAINTAINER:=Hossein

LUCI_TITLE:=LuCI support for Agent Switch (AI agent access control)
LUCI_DEPENDS:=+luci-base +rpcd +rpcd-mod-ucode
LUCI_PKGARCH:=all

define Package/$(PKG_NAME)/conffiles
/etc/config/agent-switch
endef

include ../../luci.mk

# call BuildPackage - OpenWrt buildroot signature
$(eval $(call BuildPackage,$(PKG_NAME)))
