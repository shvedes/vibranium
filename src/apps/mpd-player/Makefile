# Native MPD player component: the worker (vb-app-mpd-player, four MPD
# connections, artwork cache, lyrics) plus the
# standalone GUI (vb-app-mpd-player, org.vibranium.MpdPlayer)
# hosting the moved shell QML under the plain Qt host with a
# pinned Vibranium.Common bundle copy.
#
#   make                         build into ./build/{bin,lib,obj} and stage
#                                the bundle QML under ./build/qml
#   make BUILD_DIR=...          build somewhere else (tests use a temp dir)
#   make metadata|fingerprint   print the update metadata/fingerprint
#   make test                   build and run the unit binary
#   make clean                  remove this build directory

CXX ?= clang++
CC ?= clang
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
include ../../build/deps.mk

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Network 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Network 2>/dev/null)

CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS)

COMPONENT_ID := apps/mpd-player
COMPONENT_PROTOCOL := 1
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_PROBE_ARGV := --probe
COMPONENT_EXECUTABLES := vb-app-mpd-player
COMPONENT_BUNDLE := mpd-player
COMPONENT_BUNDLE_QML := qml
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := . ../../lib/ipc ../../lib/mediainfo ../../lib/image ../../lib/lyrics ../../lib/host ../../lib/paths ../../lib/session ../../lib/portalclient ../../lib/daemonclient
PKG_DEPS := Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent vips
PKG_DEPS_OPTIONAL := libmediainfo
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

# The IPC and MediaInfo archives are build inputs, not installed libraries.
# They live outside build/lib so two components that link them cannot stage
# the same payload; the staging step copies every file under lib/ into the
# generation.
LIB_DIR := $(BUILD_DIR)/static

include ../../build/component.mk

$(call vb_require_pkg_config,Qt6 development files for the application and the shared host library,Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent,qt6-base qt6-declarative)
$(call vb_require_pkg_config,GIO$(vb_comma) systemd and PulseAudio development files for the shared host library,gio-2.0 gio-unix-2.0 libsystemd libpulse,glib2 systemd-libs libpulse)
$(call vb_require_pkg_config,libvips development files for the shared image library,vips,libvips)

include ../../lib/ipc/build.mk
include ../../lib/mediainfo/build.mk
include ../../lib/image/build.mk
include ../../lib/lyrics/build.mk
include ../../lib/host/build.mk
include ../../lib/session/build.mk

TARGET := $(BIN_DIR)/vb-app-mpd-player
SOURCES := src/mpdclient.cpp src/service.cpp src/library.cpp src/backendtypes.cpp src/queue_library.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/mpd/%.o,$(SOURCES))
DEPS := $(OBJECTS:.o=.d)

.PHONY: all clean test stage-qml
.DEFAULT_GOAL := all

MOC ?= $(firstword $(wildcard $(shell qmake6 -query QT_INSTALL_LIBEXECS 2>/dev/null)/moc \
                        $(shell qmake6 -query QT_INSTALL_BINS 2>/dev/null)/moc \
                        /usr/lib/qt6/libexec/moc /usr/lib/qt6/moc) moc)
APP_QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Concurrent 2>/dev/null)
APP_QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Concurrent 2>/dev/null)
# The host/session archives compile against Gui/Qml headers; the
# worker objects simply gain unused include paths.
CPPFLAGS += $(APP_QT_CFLAGS)

# GUI application: host/session archives plus portal and
# daemon clients, the same set the other apps link.
APP_SOURCES := app/main.cpp app/mpdbridge.cpp app/mpdbackendbridge.cpp
APP_OBJECTS := $(patsubst app/%.cpp,$(OBJ_DIR)/mpdapp/%.o,$(APP_SOURCES))
BRIDGE_MOC := $(OBJ_DIR)/mpdapp/moc_mpdbridge.cpp
BRIDGE_MOC_OBJ := $(OBJ_DIR)/mpdapp/moc_mpdbridge.o
BACKEND_MOC := $(OBJ_DIR)/mpdapp/moc_mpdbackendbridge.cpp
BACKEND_MOC_OBJ := $(OBJ_DIR)/mpdapp/moc_mpdbackendbridge.o
APP_DEPS := $(APP_OBJECTS:.o=.d) $(BRIDGE_MOC_OBJ:.o=.d) $(BACKEND_MOC_OBJ:.o=.d)

STAGE_QML := $(BUILD_DIR)/qml
COMMON_QML := $(NATIVE_ROOT)/../src/ui-kit/Vibranium/Common

all: $(TARGET) stage-qml

$(TARGET): $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) $(APP_OBJECTS) $(BRIDGE_MOC_OBJ) $(BACKEND_MOC_OBJ) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(APP_OBJECTS) $(BRIDGE_MOC_OBJ) $(BACKEND_MOC_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) $(APP_QT_LIBS) -ldl $(LDLIBS)


$(OBJ_DIR)/mpdapp/%.o: app/%.cpp app/mpdbridge.h app/mpdbackendbridge.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(BRIDGE_MOC): app/mpdbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $(APP_QT_CFLAGS) $< -o $@

$(BRIDGE_MOC_OBJ): $(BRIDGE_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(BACKEND_MOC): app/mpdbackendbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $(APP_QT_CFLAGS) $< -o $@

$(BACKEND_MOC_OBJ): $(BACKEND_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

# Dev-tree mirror of the bundle layout vb-native stages.
stage-qml:
	@mkdir -p $(STAGE_QML)/Vibranium
	rm -rf $(STAGE_QML)/MpdPlayer $(STAGE_QML)/Vibranium/Common
	cp -a $(COMPONENT_DIR)/qml/MpdPlayer $(STAGE_QML)/MpdPlayer
	cp -a $(COMMON_QML) $(STAGE_QML)/Vibranium/Common

$(OBJ_DIR)/mpd/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

TEST_BIN := $(BUILD_DIR)/tests/mpd-unit
UNIT_SOURCES := src/mpdclient.cpp src/service.cpp src/library.cpp src/backendtypes.cpp src/queue_library.cpp
UNIT_OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/mpd/%.o,$(UNIT_SOURCES))

$(TEST_BIN): $(UNIT_OBJECTS) $(OBJ_DIR)/mpd/unit_main.o $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) $(VB_PATHS_OBJECTS) Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(UNIT_OBJECTS) $(OBJ_DIR)/mpd/unit_main.o $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) $(VB_PATHS_OBJECTS) $(LDLIBS) $(APP_QT_LIBS)

$(OBJ_DIR)/mpd/unit_main.o: tests/unit_main.cpp src/mpdclient.h src/service.h src/library.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

test: $(TEST_BIN)
	$(TEST_BIN)

# Test-only stdio backend harness: speaks the original JSON-lines protocol so
# the stdio suites keep working without shipping transport code in the app.
HARNESS_BIN := $(BUILD_DIR)/tests/mpd-backend-harness
HARNESS_OBJ := $(OBJ_DIR)/mpd/backend_harness.o

$(HARNESS_OBJ): tests/backend_harness.cpp src/service.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

$(HARNESS_BIN): $(UNIT_OBJECTS) $(HARNESS_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) $(VB_PATHS_OBJECTS) Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(UNIT_OBJECTS) $(HARNESS_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) $(VB_PATHS_OBJECTS) $(LDLIBS) $(APP_QT_LIBS)

.PHONY: backend-harness
backend-harness: $(HARNESS_BIN)

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
-include $(APP_DEPS)
