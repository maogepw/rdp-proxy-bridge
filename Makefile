# RDP Proxy Bridge — 构建（无 SPM，swiftc 直接编译）
SDK  := $(shell xcrun --sdk macosx --show-sdk-path)
TARGET := arm64-apple-macosx26.0
SRC  := Sources
BIN  := build
SWIFTC ?= swiftc

# CLI：含 main.swift（顶层入口），不加 -parse-as-library；Helper/ 是独立守护进程，排除
CLI_SRCS := $(shell find $(SRC) -name '*.swift' ! -path '*/App/*' ! -path '*/Helper/*')
# GUI：排除 main.swift（含 Helper/main.swift），加 -parse-as-library（App/ 提供 @main）
GUI_SRCS := $(shell find $(SRC) -name '*.swift' ! -name 'main.swift')

.PHONY: all cli selftest helper app clean
all: cli

cli:
	@mkdir -p $(BIN)
	$(SWIFTC) -target $(TARGET) -sdk $(SDK) -O \
		-framework Foundation \
		$(CLI_SRCS) -o $(BIN)/proxybridge
	@echo "built: $(BIN)/proxybridge"

# 仅自检（快速回归）
selftest: cli
	./$(BIN)/proxybridge selftest

# 特权助手守护进程（装到 app bundle 内，installHelper 时拷去 /Library/PrivilegedHelperTools）
helper:
	@mkdir -p $(BIN)
	$(SWIFTC) -target $(TARGET) -sdk $(SDK) -O \
		-framework Foundation \
		$(SRC)/Helper/main.swift -o $(BIN)/RDPProxyBridgeHelper
	# macOS 26 swiftc 默认 ad-hoc 签输出；CI runner（macos-15）不签 → 外层 bundle
	# codesign 会报 "code object is not signed at all In subcomponent"。显式补签。
	@codesign --force --sign - $(BIN)/RDPProxyBridgeHelper >/dev/null 2>&1 || true
	@echo "built: $(BIN)/RDPProxyBridgeHelper"

# .app bundle（App/ 提供 @main，排除 main.swift）
app: helper
	@test -n "$$(find $(SRC)/App -name '*.swift' 2>/dev/null)" || (echo "App/ 为空：无 GUI"; exit 1)
	@mkdir -p $(BIN)/ProxyBridge.app/Contents/MacOS
	@mkdir -p $(BIN)/ProxyBridge.app/Contents/Resources
	$(SWIFTC) -parse-as-library -target $(TARGET) -sdk $(SDK) -O \
		-framework SwiftUI -framework AppKit -framework Foundation -framework ServiceManagement \
		$(GUI_SRCS) -o $(BIN)/ProxyBridge.app/Contents/MacOS/ProxyBridge
	cp Info.plist $(BIN)/ProxyBridge.app/Contents/Info.plist
	cp $(BIN)/RDPProxyBridgeHelper $(BIN)/ProxyBridge.app/Contents/MacOS/RDPProxyBridgeHelper
	@mkdir -p $(BIN)/ProxyBridge.app/Contents/Scripts
	cp scripts/uninstall-helper.sh $(BIN)/ProxyBridge.app/Contents/Scripts/
	chmod +x $(BIN)/ProxyBridge.app/Contents/Scripts/uninstall-helper.sh
	@test -f Resources/AppIcon.icns && cp Resources/AppIcon.icns $(BIN)/ProxyBridge.app/Contents/Resources/AppIcon.icns || true
	# ad-hoc 默认 designated requirement 绑定 cdhash（每次重编都会变 → TCC "访问其他 App 数据"授权失效反复弹）。
	# 固定为 identifier requirement：同一 Bundle ID 重建后 requirement 不变，已授予的 TCC 授权可续用。
	@codesign --force --sign - --identifier local.yg.rdp-proxy-bridge \
		--requirements '=designated => identifier "local.yg.rdp-proxy-bridge"' \
		--timestamp=none $(BIN)/ProxyBridge.app >/dev/null
	@echo "built: $(BIN)/ProxyBridge.app"

dmg: app
	@rm -rf $(BIN)/dmgroot && mkdir -p $(BIN)/dmgroot
	cp -R $(BIN)/ProxyBridge.app $(BIN)/dmgroot/
	ln -s /Applications $(BIN)/dmgroot/Applications
	hdiutil create -volname "RDP Proxy Bridge" -srcfolder $(BIN)/dmgroot -ov -format UDZO $(BIN)/RDP-Proxy-Bridge.dmg
	@echo "dmg: $(BIN)/RDP-Proxy-Bridge.dmg"

clean:
	rm -rf $(BIN)
