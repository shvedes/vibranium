# Native Paint application (org.vibranium.Paint): the
# standalone paint window. Backend-less by design - the raster
# document lives in QML-land, and this process is only the
# window, the session name and AppControl1.
#
#   make                         build into ./build/{bin,obj} and stage
#                                the bundle QML under ./build/qml
#   make BUILD_DIR=...           build somewhere else (tests use a temp dir)
#   make metadata|fingerprint    print the update metadata/fingerprint
#   make clean                   remove this build directory
#
# The bundle staging (COMPONENT_BUNDLE) copies qml/ plus the pinned
# Vibranium.Common tree into the generation; stage-qml below is the
# same layout under BUILD_DIR so the in-tree binary runs from its
# build directory (the host's bundle-dir derivation finds ../qml).

AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
include ../../build/deps.mk
# PATH's moc may be another Qt major version; prefer the Qt6 tools.
MOC ?= $(firstword $(wildcard $(shell qmake6 -query QT_INSTALL_LIBEXECS 2>/dev/null)/moc \
                        $(shell qmake6 -query QT_INSTALL_BINS 2>/dev/null)/moc \
                        /usr/lib/qt6/libexec/moc /usr/lib/qt6/moc) moc)

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)

CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS)

COMPONENT_ID := apps/paint
COMPONENT_PROTOCOL := 1
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_PROBE_ARGV := --probe
COMPONENT_EXECUTABLES := vb-app-paint
COMPONENT_LIBRARIES :=
COMPONENT_BUNDLE := paint
COMPONENT_BUNDLE_QML := qml
COMPONENT_SOURCE_PATHS := . ../../lib/host ../../lib/paths ../../lib/session ../../lib/portalclient ../../lib/daemonclient
PKG_DEPS := Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent
PKG_DEPS_OPTIONAL :=
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

# The host/session/daemonclient archives are build inputs, not installed
# libraries. They live outside build/lib so two components that link them
# cannot stage the same payload; the staging step copies every file under
# lib/ into the generation.
LIB_DIR := $(BUILD_DIR)/static

include ../../build/component.mk

$(call vb_require_pkg_config,Qt6 development files for the application and the shared host library,Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent,qt6-base qt6-declarative)
$(call vb_require_pkg_config,GIO$(vb_comma) systemd and PulseAudio development files for the shared host library,gio-2.0 gio-unix-2.0 libsystemd libpulse,glib2 systemd-libs libpulse)

include ../../lib/host/build.mk
include ../../lib/session/build.mk

TARGET := $(BIN_DIR)/vb-app-paint
SOURCES := app/main.cpp app/paintbridge.cpp
OBJECTS := $(patsubst app/%.cpp,$(OBJ_DIR)/paint/%.o,$(SOURCES))
BRIDGE_MOC := $(OBJ_DIR)/paint/moc_paintbridge.cpp
BRIDGE_MOC_OBJ := $(OBJ_DIR)/paint/moc_paintbridge.o
DEPS := $(OBJECTS:.o=.d) $(BRIDGE_MOC_OBJ:.o=.d)

STAGE_QML := $(BUILD_DIR)/qml
COMMON_QML := $(NATIVE_ROOT)/../src/ui-kit/Vibranium/Common

.PHONY: all clean stage-qml
.DEFAULT_GOAL := all

all: $(TARGET) stage-qml

$(TARGET): $(OBJECTS) $(BRIDGE_MOC_OBJ) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(BRIDGE_MOC_OBJ) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) $(LDLIBS) -ldl

$(OBJ_DIR)/paint/%.o: app/%.cpp app/paintbridge.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(BRIDGE_MOC): app/paintbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $< -o $@

$(BRIDGE_MOC_OBJ): $(BRIDGE_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

# Dev-tree mirror of the bundle layout vb-native stages: the app QML
# under qml/Paint plus the pinned Common copy, so the binary finds
# its imports through the host's <exe-dir>/../qml derivation.
stage-qml:
	@mkdir -p $(STAGE_QML)/Vibranium
	rm -rf $(STAGE_QML)/Paint $(STAGE_QML)/Vibranium/Common
	cp -a $(COMPONENT_DIR)/qml/Paint $(STAGE_QML)/Paint
	cp -a $(COMMON_QML) $(STAGE_QML)/Vibranium/Common

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
