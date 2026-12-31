# Native media-player component: the JSONL worker (vb-app-media-player,
# unchanged protocol) plus the standalone GUI
# (vb-app-media-player, org.vibranium.MediaPlayer) hosting the moved
# shell QML under the plain Qt host with a pinned Vibranium.Common
# bundle copy.
#
#   make                         build into ./build/{bin,lib,obj} and stage
#                                the bundle QML under ./build/qml
#   make BUILD_DIR=...          build somewhere else (tests use a temp dir)
#   make metadata|fingerprint   print the update metadata/fingerprint
#   make clean                  remove this build directory

CXX ?= clang++
CC ?= clang
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
include ../../build/deps.mk

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
AV_CFLAGS := $(shell $(PKG_CONFIG) --cflags libavformat libavcodec libswscale libswresample libavutil 2>/dev/null)
AV_LIBS := $(shell $(PKG_CONFIG) --libs libavformat libavcodec libswscale libswresample libavutil 2>/dev/null)
AV_FOUND := $(shell $(PKG_CONFIG) --exists libavformat libavcodec libswscale libswresample libavutil 2>/dev/null && echo yes)

ifeq ($(AV_FOUND),yes)
AV_CPPFLAGS := $(AV_CFLAGS)
LDLIBS_AV := $(AV_LIBS)
else
# The backend still builds and serves every non-preview command; preview
# jobs report "unavailable" from the worker probe. Package provisioning
# for the FFmpeg libraries is an installer concern (see ARCHITECTURE.md).
AV_CPPFLAGS :=
LDLIBS_AV :=
endif

CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) $(AV_CPPFLAGS) -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS) $(LDLIBS_AV)

COMPONENT_ID := apps/media-player
COMPONENT_PROTOCOL := 1
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_PROBE_ARGV := --probe
COMPONENT_EXECUTABLES := vb-app-media-player
COMPONENT_LIBRARIES :=
COMPONENT_BUNDLE := media-player
COMPONENT_BUNDLE_QML := qml
COMPONENT_SOURCE_PATHS := . ../../lib/ipc ../../lib/mediainfo ../../lib/image ../../lib/host ../../lib/paths ../../lib/session ../../lib/portalclient ../../lib/daemonclient
PKG_DEPS := Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent Qt6Multimedia libavformat libavcodec libswscale libswresample libavutil vips
PKG_DEPS_OPTIONAL := libmediainfo
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

# The IPC, MediaInfo and worker archives are build inputs, not installed
# libraries. They live outside build/lib so two components that link them
# cannot stage the same payload; the staging step copies every file under
# lib/ into the generation.
LIB_DIR := $(BUILD_DIR)/static

include ../../build/component.mk

$(call vb_require_pkg_config,Qt6 development files for the application and the shared host library,Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent,qt6-base qt6-declarative)
$(call vb_require_pkg_config,GIO$(vb_comma) systemd and PulseAudio development files for the shared host library,gio-2.0 gio-unix-2.0 libsystemd libpulse,glib2 systemd-libs libpulse)
$(call vb_require_pkg_config,libvips development files for the shared image library,vips,libvips)

include ../../lib/ipc/build.mk
include ../../lib/mediainfo/build.mk
include ../../lib/image/build.mk
include ../../lib/host/build.mk
include ../../lib/session/build.mk

TARGET := $(BIN_DIR)/vb-app-media-player
SOURCES := src/dispatcher.cpp src/encode.cpp src/metadata.cpp \
           src/previewservice.cpp src/previewworker.cpp \
           src/exportservice.cpp src/imageworker.cpp src/imagery.cpp \
           src/localworker.cpp src/mpris.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/mp/%.o,$(SOURCES))
DEPS := $(OBJECTS:.o=.d)

# mpris.cpp needs moc for the two adaptor classes.
MOC := $(firstword $(wildcard /usr/lib/qt6/moc /usr/lib/qt6/libexec/moc /usr/lib/*/qt6/moc) moc)
MPRIS_MOC := $(OBJ_DIR)/mp/mpris.moc
$(OBJ_DIR)/mp/mpris.o: $(MPRIS_MOC)
$(OBJ_DIR)/mp/mpris.o: CPPFLAGS += -I$(OBJ_DIR)/mp
$(MPRIS_MOC): src/mpris.h Makefile
	@mkdir -p $(@D)
	$(MOC) -I$(COMPONENT_DIR)/src $(shell $(PKG_CONFIG) --cflags Qt6DBus Qt6Core 2>/dev/null) $< -o $@

# GUI application: links the static host/session archives plus
# the portal and daemon clients, the same set the Settings app links.
APP_SOURCES := app/main.cpp app/mediaplayerbridge.cpp app/mediaplayerbackendbridge.cpp
APP_OBJECTS := $(patsubst app/%.cpp,$(OBJ_DIR)/mpapp/%.o,$(APP_SOURCES))
BRIDGE_MOC := $(OBJ_DIR)/mpapp/moc_mediaplayerbridge.cpp
BRIDGE_MOC_OBJ := $(OBJ_DIR)/mpapp/moc_mediaplayerbridge.o
BACKEND_MOC := $(OBJ_DIR)/mpapp/moc_mediaplayerbackendbridge.cpp
BACKEND_MOC_OBJ := $(OBJ_DIR)/mpapp/moc_mediaplayerbackendbridge.o
APP_DEPS := $(APP_OBJECTS:.o=.d) $(BRIDGE_MOC_OBJ:.o=.d) $(BACKEND_MOC_OBJ:.o=.d)

STAGE_QML := $(BUILD_DIR)/qml
COMMON_QML := $(NATIVE_ROOT)/../src/ui-kit/Vibranium/Common

.PHONY: all clean stage-qml
.DEFAULT_GOAL := all

all: $(TARGET) stage-qml

$(TARGET): $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(BRIDGE_MOC_OBJ) $(BACKEND_MOC_OBJ) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) $(APP_OBJECTS)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(APP_OBJECTS) $(BRIDGE_MOC_OBJ) $(BACKEND_MOC_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) -ldl $(LDLIBS)

$(OBJ_DIR)/mp/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(OBJ_DIR)/mpapp/%.o: app/%.cpp app/mediaplayerbridge.h app/mediaplayerbackendbridge.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(BRIDGE_MOC): app/mediaplayerbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $< -o $@

$(BRIDGE_MOC_OBJ): $(BRIDGE_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(BACKEND_MOC): app/mediaplayerbackendbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $< -o $@

$(BACKEND_MOC_OBJ): $(BACKEND_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

# Dev-tree mirror of the bundle layout vb-native stages: the app QML
# under qml/MediaPlayer plus the pinned Common copy, so the binary
# finds its imports through the host's <exe-dir>/../qml derivation
# and the in-tree fallback in main().
stage-qml:
	@mkdir -p $(STAGE_QML)/Vibranium
	rm -rf $(STAGE_QML)/MediaPlayer $(STAGE_QML)/Vibranium/Common
	cp -a $(COMPONENT_DIR)/qml/MediaPlayer $(STAGE_QML)/MediaPlayer
	cp -a $(COMMON_QML) $(STAGE_QML)/Vibranium/Common

# Test-only stdio backend harness: speaks the original JSON-lines protocol so
# the stdio suites keep working without shipping transport/worker code in the app.
HARNESS_BIN := $(BUILD_DIR)/tests/media-player-backend-harness
HARNESS_OBJ := $(OBJ_DIR)/mp/backend_harness.o

$(HARNESS_OBJ): tests/backend_harness.cpp src/dispatcher.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

$(HARNESS_BIN): $(OBJECTS) $(HARNESS_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_PATHS_OBJECTS) Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(HARNESS_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_PATHS_OBJECTS) $(LDLIBS)

.PHONY: backend-harness
backend-harness: $(HARNESS_BIN)

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
-include $(APP_DEPS)
