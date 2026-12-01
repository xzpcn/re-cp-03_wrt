#!/bin/sh
# quickstart 包自带的 /etc/uci-defaults/09-quickstart 只在 PKG_UPGRADE=1
# （在线 opkg/apk 升级）时才启用服务，全新刷机首启该变量为空，守护进程
# 永远不会自启。而 luci-app-quickstart 的“网口配置”
# （admin/network/interfaceconfig）等菜单要求 pgrep quickstart 成功才会注册，
# 守护进程不运行菜单就不出现。本脚本在 S10 boot 阶段执行，只需 enable，
# 随后的 S92 会按启动顺序拉起服务。
[ -x /etc/init.d/quickstart ] || exit 0

/etc/init.d/quickstart enable

if [ -x /etc/init.d/startdhns ]; then
	/etc/init.d/startdhns enable
fi

exit 0
