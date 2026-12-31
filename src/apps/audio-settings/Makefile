# Native audio-settings component.
#
#   make                         build into ./build/{bin,lib,obj}
#   make BUILD_DIR=...          build somewhere else (tests use a temp dir)
#   make metadata|fingerprint   print the update metadata/fingerprint
#   make clean                  remove this build directory
#
# The backend speaks to the session's PipeWire daemon through libpipewire
# (registry, node/device params, metadata, link factory) and to the systemd
# user manager through QtDBus. libpulse is deliberately not linked: every
# operation the PulseAudio-facing tools performed has a native PipeWire or
# WirePlumber-metadata equivalent in the selected architecture (see
# ARCHITECTURE.md). WirePlumber is driven through its metadata and device
# parameters, so libwireplumber is not linked either.

CXX ?= clang++
CC ?= clang
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
include ../../build/deps.mk

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6DBus Qt6Network 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6DBus Qt6Network 2>/dev/null)
PW_CFLAGS := $(shell $(PKG_CONFIG) --cflags libpipewire-0.3 libspa-0.2 2>/dev/null)
PW_LIBS := $(shell $(PKG_CONFIG) --libs libpipewire-0.3 libspa-0.2 2>/dev/null)
PW_FOUND := $(shell $(PKG_CONFIG) --exists libpipewire-0.3 libspa-0.2 2>/dev/null && echo yes)

ifeq ($(PW_FOUND),yes)
PW_CPPFLAGS := $(PW_CFLAGS)
LDLIBS_PW := $(PW_LIBS)
else
# The backend still builds and serves its protocol with graph operations
# reporting "unavailable"; package provisioning for libpipewire is an
# installer concern (see ARCHITECTURE.md).
PW_CPPFLAGS :=
LDLIBS_PW :=
endif

CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) $(PW_CPPFLAGS) -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS) $(LDLIBS_PW)

COMPONENT_ID := apps/audio-settings
COMPONENT_PROTOCOL := 1
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_PROBE_ARGV := --probe
COMPONENT_EXECUTABLES := vb-app-audio-settings vb-audio-coordinator
COMPONENT_BUNDLE := audio-settings
COMPONENT_BUNDLE_QML := qml
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := . ../../lib/ipc ../../lib/host ../../lib/paths ../../lib/session ../../lib/portalclient ../../lib/daemonclient
PKG_DEPS := Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent libpipewire-0.3 libspa-0.2
PKG_DEPS_OPTIONAL := wireplumber-0.5 libpulse
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

# The IPC archive is a build input, not an installed library. It lives outside
# build/lib so two components that link it cannot stage the same payload; the
# staging step copies every file under lib/ into the generation.
LIB_DIR := $(BUILD_DIR)/ipc

include ../../build/component.mk

$(call vb_require_pkg_config,Qt6 development files for the application and the shared host library,Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent,qt6-base qt6-declarative)
$(call vb_require_pkg_config,GIO$(vb_comma) systemd and PulseAudio development files for the shared host library,gio-2.0 gio-unix-2.0 libsystemd libpulse,glib2 systemd-libs libpulse)

include ../../lib/ipc/build.mk
include ../../lib/host/build.mk
include ../../lib/session/build.mk

TARGET := $(BIN_DIR)/vb-app-audio-settings
COORDINATOR := $(BIN_DIR)/vb-audio-coordinator
SOURCES := src/service.cpp src/graph.cpp src/equalizer.cpp src/pairing.cpp src/backendtypes.cpp
UNIT_SOURCES := src/equalizer.cpp src/pairing.cpp src/backendtypes.cpp src/backendjs.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/as/%.o,$(SOURCES))
BACKEND_OBJECTS := $(OBJ_DIR)/as/main.o $(OBJ_DIR)/as/coordinatorprotocol.o $(OBJ_DIR)/as/backendjs.o
COORDINATOR_MOC := $(OBJ_DIR)/as/moc_coordinatoradaptor.cpp
COORDINATOR_MOC_OBJ := $(OBJ_DIR)/as/moc_coordinatoradaptor.o
COORDINATOR_OBJECTS := $(OBJ_DIR)/as/coordinator.o $(OBJ_DIR)/as/coordinatoradaptor.o $(COORDINATOR_MOC_OBJ)
DEPS := $(OBJECTS:.o=.d) $(BACKEND_OBJECTS:.o=.d) $(COORDINATOR_OBJECTS:.o=.d)

.PHONY: all clean test stage-qml
.DEFAULT_GOAL := all

MOC ?= $(firstword $(wildcard $(shell qmake6 -query QT_INSTALL_LIBEXECS 2>/dev/null)/moc \
                        $(shell qmake6 -query QT_INSTALL_BINS 2>/dev/null)/moc \
                        /usr/lib/qt6/libexec/moc /usr/lib/qt6/moc) moc)
APP_QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
APP_QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
CPPFLAGS += $(APP_QT_CFLAGS)

# GUI application: host/session archives plus portal and
# daemon clients, the same set the other apps link.
APP_SOURCES := app/main.cpp app/audiobridge.cpp app/audiobackendbridge.cpp
APP_OBJECTS := $(patsubst app/%.cpp,$(OBJ_DIR)/asapp/%.o,$(APP_SOURCES))
BRIDGE_MOC := $(OBJ_DIR)/asapp/moc_audiobridge.cpp
BRIDGE_MOC_OBJ := $(OBJ_DIR)/asapp/moc_audiobridge.o
BACKEND_MOC := $(OBJ_DIR)/asapp/moc_audiobackendbridge.cpp
BACKEND_MOC_OBJ := $(OBJ_DIR)/asapp/moc_audiobackendbridge.o
APP_DEPS := $(APP_OBJECTS:.o=.d) $(BRIDGE_MOC_OBJ:.o=.d) $(BACKEND_MOC_OBJ:.o=.d)

STAGE_QML := $(BUILD_DIR)/qml
COMMON_QML := $(NATIVE_ROOT)/../src/ui-kit/Vibranium/Common

all: $(TARGET) $(COORDINATOR) stage-qml

$(TARGET): $(OBJECTS) $(BACKEND_OBJECTS) $(APP_OBJECTS) $(BRIDGE_MOC_OBJ) $(BACKEND_MOC_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $^ $(APP_QT_LIBS) -ldl $(LDLIBS)

$(COORDINATOR): $(OBJECTS) $(COORDINATOR_OBJECTS) $(VB_DAEMONCLIENT_LIBRARY) $(VB_NATIVE_IPC_LIBRARY) $(VB_PATHS_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $^ $(LDLIBS)


$(OBJ_DIR)/asapp/%.o: app/%.cpp app/audiobridge.h app/audiobackendbridge.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -I../../lib/host/include -I../../lib/session/include -I../../lib/portalclient/include -I../../lib/daemonclient/include -c -o $@ $<

$(BRIDGE_MOC): app/audiobridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $(APP_QT_CFLAGS) $< -o $@

$(BRIDGE_MOC_OBJ): $(BRIDGE_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(BACKEND_MOC): app/audiobackendbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $(APP_QT_CFLAGS) $< -o $@

$(BACKEND_MOC_OBJ): $(BACKEND_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

# Dev-tree mirror of the bundle layout vb-native stages.
stage-qml:
	@mkdir -p $(STAGE_QML)/Vibranium
	rm -rf $(STAGE_QML)/AudioSettings $(STAGE_QML)/Vibranium/Common
	cp -a $(COMPONENT_DIR)/qml/AudioSettings $(STAGE_QML)/AudioSettings
	cp -a $(COMMON_QML) $(STAGE_QML)/Vibranium/Common

MOC ?= $(firstword $(wildcard $(shell qmake6 -query QT_INSTALL_LIBEXECS 2>/dev/null)/moc \
                        $(shell qmake6 -query QT_INSTALL_BINS 2>/dev/null)/moc \
                        /usr/lib/qt6/libexec/moc /usr/lib/qt6/moc) moc)
$(OBJ_DIR)/as/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(COORDINATOR_MOC): src/coordinatoradaptor.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Isrc $(QT_CFLAGS) $< -o $@

$(COORDINATOR_MOC_OBJ): $(COORDINATOR_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

TEST_BIN := $(BUILD_DIR)/tests/as-unit

# The unit binary links the same translation-unit objects the service
# binary is built from, so one make invocation that builds both (the
# test artifact preparation does) compiles each shared source once.
UNIT_OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/as/%.o,$(UNIT_SOURCES))

$(TEST_BIN): $(UNIT_OBJECTS) $(OBJ_DIR)/as/unit_main.o src/equalizer.h src/pairing.h src/backendtypes.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(UNIT_OBJECTS) $(OBJ_DIR)/as/unit_main.o $(LDLIBS) $(APP_QT_LIBS)

$(OBJ_DIR)/as/unit_main.o: tests/unit_main.cpp src/equalizer.h src/pairing.h src/backendtypes.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

test: $(TEST_BIN)
	$(TEST_BIN)

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
-include $(APP_DEPS)
