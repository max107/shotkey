# shotkey: Cmd+Shift+4 screenshots and Cmd+Shift+3 silent screen recordings through ScreenCaptureKit.
#
#   make                       build build/shotkey.app (release, signed)
#   make install               copy the app to ~/Applications, start it as a LaunchAgent
#   make uninstall             stop it, remove the LaunchAgent and the app
#   make system-shortcuts-off  turn off the system Cmd+Shift+3/4 shortcuts (shotkey takes both)
#   make system-shortcuts-on   turn them back on
#   make status                launchd state of the agent
#   make log                   follow the agent log
#   make run                   run the freshly built binary in the foreground
#
# SIGN_IDENTITY defaults to the self-signed "Local Code Signing" certificate
# when the login keychain has it (see README), else to ad-hoc ("-"). Ad-hoc
# ties the Screen Recording grant to this exact build, so it has to be granted
# again after every reinstall; a certificate keeps the grant across rebuilds.
LOCAL_IDENTITY := Local Code Signing

VERSION       ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo 0.0.0)
SIGN_IDENTITY ?= $(shell security find-identity -p codesigning 2>/dev/null | grep -q '"$(LOCAL_IDENTITY)"' && echo '$(LOCAL_IDENTITY)' || echo -)
MACOS_MIN     ?= 15.0
ARCH          ?= $(shell uname -m)
LABEL         := com.falaleev.shotkey

SRC        := $(wildcard Sources/shotkey/*.swift)
APP        := build/shotkey.app
BIN        := build/shotkey
DEST       := $(HOME)/Applications/shotkey.app
EXECUTABLE := $(DEST)/Contents/MacOS/shotkey
PLIST      := $(HOME)/Library/LaunchAgents/$(LABEL).plist
LOG        := $(HOME)/Library/Logs/shotkey.log
DOMAIN     := gui/$(shell id -u)

# AppleSymbolicHotKeys ids of the screenshot shortcuts and their default keys:
# 28 Cmd+Shift+3 file, 29 Ctrl+Cmd+Shift+3 clipboard,
# 30 Cmd+Shift+4 file, 31 Ctrl+Cmd+Shift+4 clipboard.
# parameters: character code, key code, modifier mask
HOTKEYS          := 28:51,20,1179648 29:51,20,1441792 30:52,21,1179648 31:52,21,1441792
ACTIVATE_SETTINGS := /System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings

.PHONY: all build app install uninstall system-shortcuts-off system-shortcuts-on status log run clean

all: app

build: $(BIN)

# plain swiftc: a few source files need no SwiftPM
$(BIN): $(SRC)
	mkdir -p build
	swiftc -O -target $(ARCH)-apple-macos$(MACOS_MIN) -o $@ $(SRC)

app: build
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS
	cp $(BIN) $(APP)/Contents/MacOS/shotkey
	sed 's/@VERSION@/$(VERSION)/g' Resources/Info.plist > $(APP)/Contents/Info.plist
	codesign --force --options runtime --sign "$(SIGN_IDENTITY)" --identifier $(LABEL) $(APP)
	codesign --verify --strict $(APP)
	@echo "built $(APP) ($(VERSION))"

install: app
	launchctl bootout $(DOMAIN)/$(LABEL) 2>/dev/null || true
	rm -rf $(DEST)
	mkdir -p $(dir $(DEST)) $(dir $(PLIST))
	cp -R $(APP) $(DEST)
	sed -e 's|@LABEL@|$(LABEL)|g' -e 's|@EXECUTABLE@|$(EXECUTABLE)|g' -e 's|@LOG@|$(LOG)|g' \
		Resources/launchagent.plist > $(PLIST)
	launchctl bootstrap $(DOMAIN) $(PLIST)
	@echo "installed $(DEST); grant Screen Recording to shotkey if asked, then run make system-shortcuts-off"

uninstall:
	launchctl bootout $(DOMAIN)/$(LABEL) 2>/dev/null || true
	rm -f $(PLIST)
	rm -rf $(DEST)
	@echo "shotkey removed; run make system-shortcuts-on to get the system shortcuts back"

system-shortcuts-off:
	@$(MAKE) --no-print-directory _system-shortcuts ENABLED=false

system-shortcuts-on:
	@$(MAKE) --no-print-directory _system-shortcuts ENABLED=true

_system-shortcuts:
	@for h in $(HOTKEYS); do \
		id=$${h%%:*}; p=$${h#*:}; c=$${p%%,*}; rest=$${p#*,}; k=$${rest%%,*}; m=$${rest#*,}; \
		defaults write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add $$id \
			"<dict><key>enabled</key><$(ENABLED)/><key>value</key><dict><key>parameters</key><array><integer>$$c</integer><integer>$$k</integer><integer>$$m</integer></array><key>type</key><string>standard</string></dict></dict>"; \
	done
	$(ACTIVATE_SETTINGS) -u
	@echo "system screenshot shortcuts enabled=$(ENABLED)"

status:
	@launchctl print $(DOMAIN)/$(LABEL) 2>/dev/null | grep -E '^\s*(state|pid|last exit code) =' \
		|| echo "shotkey: not installed"

log:
	tail -f $(LOG)

run: build
	$(BIN)

clean:
	rm -rf build
