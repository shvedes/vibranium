# Test driver for the host/session libraries. Builds one binary
# (host-driver) used by src/lib/host/tests/unit/host-unit-test.sh.
#
#   make                build into ./build
#   make BUILD_DIR=...  build somewhere else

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
BUILD_DIR ?= $(COMPONENT_DIR)/build
override BUILD_DIR := $(abspath $(BUILD_DIR))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib
BIN_DIR ?= $(BUILD_DIR)/bin

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)

VB_CXX_STD ?= c++23
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP
LDLIBS += $(QT_LIBS)

.DEFAULT_GOAL := all
include ../build.mk
include ../../session/build.mk
$(eval $(call vb_shared_output,$(VB_HOST_PLUGIN)))

VB_HOST_LIB_DIR := $(VB_HOST_DIR)
VB_SESSION_LIB_DIR := $(VB_SESSION_DIR)

DRIVER := $(BIN_DIR)/host-driver
DRIVER_OBJECTS := $(OBJ_DIR)/host-tests/driver.o

.PHONY: all clean metadata fingerprint
all: $(DRIVER) $(VB_HOST_PLUGIN) $(VB_HOST_PLUGIN_DIR)/qmldir

# Artifact contract for tests/shell/runner/artifacts.py: this directory
# is the catalog component for the host-unit suite. The fingerprint
# covers every library source the driver links (host, session,
# portalclient, daemonclient) plus the driver and scenarios, with
# paths relative to this directory so the hash is location-stable.
metadata:
	@printf 'id=host-tests\n'
	@printf 'protocol=0\n'
	@printf 'required=1\n'
	@printf 'probe=0\n'
	@printf 'executables=host-driver\n'
	@printf 'optional_executables=\n'
	@printf 'libraries=\n'

fingerprint:
	@printf 'id=host-tests\n'
	@cd $(COMPONENT_DIR) && find ../include ../src ../qmlmodule ../Makefile ../build.mk \
		../../paths/include ../../paths/src ../../paths/build.mk \
		../../session/include ../../session/src ../../session/build.mk \
		../../portalclient/include ../../portalclient/src ../../portalclient/build.mk \
		../../daemonclient/include ../../daemonclient/src ../../daemonclient/build.mk \
		../../../build/shared.mk ../../../build/shared-libs.mk \
		./driver.cpp ./Makefile ./scenarios \
		\( -type f -o -type l \) -print0 | LC_ALL=C sort -z | \
		xargs -0 -r sha256sum | sha256sum

$(DRIVER): $(DRIVER_OBJECTS) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(DRIVER_OBJECTS) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) $(LDLIBS) -ldl

$(OBJ_DIR)/host-tests/driver.o: driver.cpp $(VB_HOST_LIB_DIR)/build.mk $(VB_SESSION_LIB_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) -I$(VB_HOST_LIB_DIR)/include -I$(VB_SESSION_LIB_DIR)/include $(CXXFLAGS) -c -o $@ $<

clean:
	rm -rf $(BUILD_DIR)

-include $(DRIVER_OBJECTS:.o=.d)
