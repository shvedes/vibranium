# Minimal C++ QML component test host (proposal-v5 §4.1).
#
# Built on vb::host::run + QQmlApplicationEngine + Qt6Test/Qt6QuickTest.
# Produces bin/vb-qml-host, which drives `import QtTest` TestCase
# documents offscreen and emits qmlprobe-compatible KV/PASS/FAIL lines
# plus a final ##DONE##.
#
#   make                  build into ./build
#   make BUILD_DIR=...    build somewhere else
#   make clean            remove this build directory
#   make smoke            build and run the smoke test
#
# The host links the same static host/session/portalclient/daemonclient
# archives as src/lib/host/tests/driver.cpp, so Vibranium.Host is
# registered statically (no plugin needed) and the import paths can be
# pinned to a staged runtime bundle.

CXX ?= clang++
CC ?= clang
ifeq ($(origin CXX),default)
CXX := clang++
endif
ifeq ($(origin CC),default)
CC := clang
endif
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
REPO_ROOT := $(abspath $(COMPONENT_DIR)/../../..)
BUILD_DIR ?= $(COMPONENT_DIR)/build
override BUILD_DIR := $(abspath $(BUILD_DIR))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib
BIN_DIR ?= $(BUILD_DIR)/bin

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent Qt6Test Qt6QuickTest 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent Qt6Test Qt6QuickTest 2>/dev/null)
HOST_CFLAGS := $(shell $(PKG_CONFIG) --cflags gio-2.0 gio-unix-2.0 libsystemd libpulse 2>/dev/null)
HOST_LIBS := $(shell $(PKG_CONFIG) --libs gio-2.0 gio-unix-2.0 libsystemd libpulse 2>/dev/null)

VB_CXX_STD ?= c++23
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
CPPFLAGS += $(QT_CFLAGS) $(HOST_CFLAGS) -fPIC -MMD -MP
CPPFLAGS += -DVB_QML_HOST_QML_DIR='"$(COMPONENT_DIR)/qml"'
CPPFLAGS += -DVB_QML_HOST_REPO_QML_DIR='"$(REPO_ROOT)/src/ui-kit"'
LDLIBS += $(QT_LIBS) $(HOST_LIBS)

.DEFAULT_GOAL := all
include $(REPO_ROOT)/src/build/deps.mk
include $(REPO_ROOT)/src/lib/host/build.mk

$(call vb_require_pkg_config,Qt6 development and test files,Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent Qt6Test Qt6QuickTest,qt6-base qt6-declarative)
$(call vb_require_pkg_config,GIO$(vb_comma) systemd and PulseAudio development files,gio-2.0 gio-unix-2.0 libsystemd libpulse,glib2 systemd-libs libpulse)

VB_HOST_LIB_DIR := $(REPO_ROOT)/src/lib/host
VB_SESSION_LIB_DIR := $(REPO_ROOT)/src/lib/session

HOST_BIN := $(BIN_DIR)/vb-qml-host
HOST_OBJECTS := $(OBJ_DIR)/qml-host/main.o $(OBJ_DIR)/qml-host/mediation.o

.PHONY: all clean smoke
all: $(HOST_BIN)

$(HOST_BIN): $(HOST_OBJECTS) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(HOST_OBJECTS) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) $(LDLIBS) -ldl

$(OBJ_DIR)/qml-host/%.o: $(COMPONENT_DIR)/%.cpp $(COMPONENT_DIR)/Makefile $(VB_HOST_HEADERS)
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) -I$(VB_HOST_LIB_DIR)/include -I$(VB_SESSION_LIB_DIR)/include $(CXXFLAGS) -c -o $@ $<

smoke: all
	$(COMPONENT_DIR)/tests/smoke.sh $(HOST_BIN)

clean:
	rm -rf $(BUILD_DIR)

-include $(HOST_OBJECTS:.o=.d)
