#!/bin/bash
# 卸载 RDP Proxy Bridge 特权助手（删软件时跑一次）
# 用法: sudo ./uninstall-helper.sh   （不带 sudo 会自动弹管理员授权）
set -e
LABEL="local.yg.rdp-proxy-bridge.helper"
if [ "$(id -u)" != "0" ]; then
  exec osascript -e "do shell script \"$0\" with administrator privileges"
fi
launchctl bootout system/"$LABEL" 2>/dev/null || true
pfctl -a rdp-proxy-bridge -F all 2>/dev/null || true
rm -f "/Library/LaunchDaemons/$LABEL.plist" \
      "/Library/PrivilegedHelperTools/RDPProxyBridgeHelper"
rm -rf "/Library/Application Support/RDPProxyBridge" "/Library/Logs/RDPProxyBridge"
echo "已卸载特权助手并清除劫持规则"
