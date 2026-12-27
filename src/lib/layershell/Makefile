# Standalone build for the layer-shell library and plugin.
#
#   make              build the static archive and the plugin into ./build
#   make BUILD_DIR=...  build somewhere else
#   make test         build and run the headless unit binary
#   make clean        remove this build directory
#
# The plugin lands at build/obj/plugins/wayland-shell-integration/
# libvb-layer-shell.so. Load it with:
#   QT_PLUGIN_PATH=$PWD/build/obj/plugins QT_WAYLAND_SHELL_INTEGRATION=vb-layer-shell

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

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6Qml Qt6WaylandClient wayland-client 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Gui Qt6Qml 2>/dev/null)

VB_CXX_STD ?= c++23
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
CFLAGS ?= -O2 -g -Wall -Wextra -Wpedantic
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP
LDLIBS += $(QT_LIBS)

.DEFAULT_GOAL := all
include build.mk

$(call vb_require_pkg_config,Qt6 and Qt Wayland development files,Qt6Core Qt6Gui Qt6Qml Qt6WaylandClient wayland-client,qt6-base qt6-declarative qt6-wayland wayland)
$(call vb_require_command,$(WAYLAND_SCANNER),wayland)
$(call vb_require_file,$(XDG_SHELL_XML),the xdg-shell protocol XML,wayland-protocols)

.PHONY: all clean test metadata fingerprint
all: $(VB_LAYER_SHELL_LIBRARY) $(VB_LAYER_SHELL_PLUGIN)

# Headless unit binary for the catalog suite native/layershell-unit.
# Links the contract archive only (no plugin, no compositor); the
# binary defaults QT_QPA_PLATFORM to offscreen when unset.
TEST_BIN := $(BUILD_DIR)/tests/layershell-unit
UNIT_OBJECT := $(OBJ_DIR)/layershell-unit/unit_main.o

test: $(TEST_BIN)
	$(TEST_BIN)

$(TEST_BIN): $(UNIT_OBJECT) $(VB_LAYER_SHELL_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(UNIT_OBJECT) $(VB_LAYER_SHELL_LIBRARY) $(LDLIBS)

$(UNIT_OBJECT): $(COMPONENT_DIR)/tests/unit_main.cpp $(COMPONENT_DIR)/include/vb/layershell/layershell.h Makefile build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

# Artifact contract for tests/shell/runner/artifacts.py: this directory
# is the catalog component for the layershell-unit suite (the same
# pattern as src/lib/host/tests). The fingerprint hashes every source
# the unit binary links, with paths relative to this directory so the
# hash is location-stable, plus toolchain and package versions.
metadata:
	@printf 'id=lib/layershell\n'
	@printf 'protocol=0\n'
	@printf 'required=1\n'
	@printf 'probe=0\n'
	@printf 'probe_argv=\n'
	@printf 'executables=\n'
	@printf 'optional_executables=\n'
	@printf 'libraries=\n'
	@printf 'bundle=\n'
	@printf 'bundle_qml=\n'

fingerprint:
	@printf 'id=lib/layershell\n'
	@printf 'protocol=0\n'
	@printf 'cxx=%s %s\n' "$$($(CXX) -dumpmachine)" "$$($(CXX) --version | head -n1)"
	@for p in Qt6Core Qt6Gui Qt6Qml Qt6WaylandClient wayland-client wayland-protocols; do \
		if $(PKG_CONFIG) --exists "$$p" 2>/dev/null; then \
			printf 'pkg:%s=%s\n' "$$p" "$$($(PKG_CONFIG) --modversion "$$p")"; \
		else \
			printf 'pkg:%s=absent\n' "$$p"; \
		fi; \
	done
	@cd $(COMPONENT_DIR) && find include src protocol Makefile build.mk tests/unit_main.cpp \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum

clean:
	rm -rf $(BUILD_DIR)

-include $(UNIT_OBJECT:.o=.d)
