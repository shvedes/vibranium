# Standalone build for the host library and its QML plugin.
#
#   make              build the archive and plugin into ./build/obj
#   make BUILD_DIR=...  build somewhere else
#   make clean        remove this build directory
#   make stage-qml-plugin
#                     build and stage the plugin into the ui-kit tree at
#                     ../../../src/ui-kit/Vibranium/Host/ (generated, gitignored;
#                     the shell cannot boot its chooser without it)
#
# The plugin lands at build/obj/Vibranium/Host/libvb-host-qml.so
# with qmldir beside it. Load with:
#   QML_IMPORT_PATH=$PWD/build/obj Vibranium.Host 1.0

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
include ../../build/deps.mk
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
HOST_CFLAGS := $(shell $(PKG_CONFIG) --cflags gio-2.0 gio-unix-2.0 libsystemd libpulse 2>/dev/null)
HOST_LIBS := $(shell $(PKG_CONFIG) --libs gio-2.0 gio-unix-2.0 libsystemd libpulse 2>/dev/null)

$(call vb_require_pkg_config,Qt6 development files,Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent,qt6-base qt6-declarative)
$(call vb_require_pkg_config,GIO$(vb_comma) systemd and PulseAudio development files,gio-2.0 gio-unix-2.0 libsystemd libpulse,glib2 systemd-libs libpulse)

VB_CXX_STD ?= c++23
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
CPPFLAGS += $(QT_CFLAGS) $(HOST_CFLAGS) -fPIC -MMD -MP

.DEFAULT_GOAL := all
include build.mk
$(eval $(call vb_shared_output,$(VB_HOST_PLUGIN)))

QML_STAGE_DIR := $(abspath $(COMPONENT_DIR)/../../../src/ui-kit/Vibranium/Host)

.PHONY: all clean stage-qml-plugin
all: $(VB_HOST_LIBRARY) $(VB_HOST_PLUGIN) $(VB_HOST_PLUGIN_DIR)/qmldir

# Stage the plugin where the shell tree imports it from
# (QML_IMPORT_PATH=<repo>/src/ui-kit, module Vibranium.Host). Both files are
# generated artifacts and are gitignored; a fresh checkout runs this
# target before the shell boots. The staged qmldir rewrite keeps the
# plugin class's qualified name - qmlmodule/qmldir's short classname
# predates the vb::host namespace.
stage-qml-plugin: all
	@mkdir -p $(QML_STAGE_DIR)
	cp $(VB_HOST_PLUGIN) $(QML_STAGE_DIR)/libvb-host-qml.so
	cp $(VB_HOST_PLUGIN_DIR)/qmldir $(QML_STAGE_DIR)/qmldir
	sed -i 's/^classname .*/classname vb::host::VbHostPlugin/' $(QML_STAGE_DIR)/qmldir

clean:
	rm -rf $(BUILD_DIR)
