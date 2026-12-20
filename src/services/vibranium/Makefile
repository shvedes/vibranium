# Native vibranium component: the single-writer settings daemon, its CLI
# client and its one-shot writer in ONE non-Qt binary (one poll loop over
# the signal pipe, the private socket, D-Bus and inotify; no threads).
#
#   make                         build into ./build/{bin,obj}
#   make BUILD_DIR=...           build somewhere else (tests use a temp dir)
#   make test                    unit binary + the scratch-tree smoke suite
#   make unit | make hooks       just the unit or the hooks binary
#   make metadata|fingerprint    print the update metadata/fingerprint
#   make clean                   remove this build directory
#
# Two extra artifacts ride the same build:
#   tests/vibranium-unit         the native unit binary (shared objects)
#   tests/vibranium-hooks        the release sources compiled with
#                                VB_TEST_HOOKS (crash points and lock
#                                holder logging for the race suite only;
#                                the release binary never contains them)

PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build

DEP_CFLAGS := $(shell $(PKG_CONFIG) --cflags dbus-1 gio-2.0 fontconfig 2>/dev/null)
DEP_LIBS := $(filter-out -lm,$(shell $(PKG_CONFIG) --libs dbus-1 gio-2.0 fontconfig 2>/dev/null))

ifeq ($(strip $(DEP_CFLAGS)),)
$(error dbus-1, gio-2.0 and fontconfig development files were not found via pkg-config)
endif
ifeq ($(strip $(DEP_LIBS)),)
$(error dbus-1, gio-2.0 and fontconfig libraries were not found via pkg-config)
endif

CXXFLAGS ?= -Os -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(DEP_CFLAGS) -MMD -MP $(HARDENING_CPPFLAGS) -ffunction-sections -fdata-sections
LDFLAGS += $(HARDENING_LDFLAGS) -Wl,--gc-sections
LDLIBS += $(DEP_LIBS)

COMPONENT_ID := services/vibranium
COMPONENT_PROTOCOL := 1
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 0
COMPONENT_EXECUTABLES := vibranium
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := . ../../lib/paths
PKG_DEPS := dbus-1 gio-2.0 fontconfig
PKG_DEPS_OPTIONAL :=
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

include ../../build/component.mk
include ../../lib/paths/build.mk

TARGET := $(BIN_DIR)/vibranium
TEST_BIN := $(BUILD_DIR)/tests/vibranium-unit
HOOKS_BIN := $(BUILD_DIR)/tests/vibranium-hooks

# Everything except main.cpp is shared with the unit binary.
CORE_SOURCES := \
	src/core/env.cpp src/core/fs.cpp src/core/hooks.cpp src/core/json.cpp \
	src/core/hypr_ipc.cpp src/core/hyprland_ipc.cpp src/core/lock.cpp src/core/memory.cpp src/core/process.cpp src/core/regex.cpp \
	src/core/sha256.cpp src/core/text.cpp \
	src/store/paths.cpp src/store/publication.cpp src/store/reply.cpp src/store/store.cpp \
	src/domains/settings/settingslib.cpp src/domains/settings/settings_domain.cpp \
	src/domains/hypr/hypreditor.cpp src/domains/hypr/hypr_domain.cpp \
	src/domains/misc/cursor.cpp src/domains/misc/fonts.cpp src/domains/misc/misc_domain.cpp \
	src/domains/theme/theme_domain.cpp src/domains/theme/template.cpp src/domains/wallpaper/wallpaper_domain.cpp \
	src/transport/loop.cpp src/transport/socket_server.cpp src/transport/dbus_service.cpp \
	src/transport/watcher.cpp src/transport/server.cpp \
	src/cli/cli.cpp src/cli/commands.cpp
SOURCES := src/main.cpp $(CORE_SOURCES)

OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/vb/%.o,$(SOURCES)) $(VB_PATHS_OBJECTS)
CORE_OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/vb/%.o,$(CORE_SOURCES)) $(VB_PATHS_OBJECTS)
HOOK_OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/vb-hooks/%.o,$(SOURCES)) $(VB_PATHS_OBJECTS)
UNIT_OBJECT := $(OBJ_DIR)/vb/tests/unit_main.o
DEPS := $(OBJECTS:.o=.d) $(HOOK_OBJECTS:.o=.d) $(UNIT_OBJECT:.o=.d)

.PHONY: all clean test unit hooks stage-daemon-assets
.DEFAULT_GOAL := all

all: $(TARGET)

stage-assets: stage-daemon-assets

# The dev build mirrors the generation's share/vibranium data layout so
# vb::paths::asset resolves the daemon catalog without a checkout override.
stage-daemon-assets:
	@mkdir -p "$(BUILD_DIR)/share/vibranium/shell/common/settings"
	@if [ -f "$(NATIVE_ROOT)/../shell/common/settings/catalog.jsonc" ]; then \
		cp -a "$(NATIVE_ROOT)/../shell/common/settings/catalog.jsonc" \
			"$(BUILD_DIR)/share/vibranium/shell/common/settings/catalog.jsonc"; \
	fi

$(TARGET): $(OBJECTS)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -static-libstdc++ -static-libgcc -o $@ $(OBJECTS) $(LDLIBS)

$(OBJ_DIR)/vb/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

$(HOOKS_BIN): $(HOOK_OBJECTS)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -static-libstdc++ -static-libgcc -o $@ $(HOOK_OBJECTS) $(LDLIBS)

$(OBJ_DIR)/vb-hooks/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) -DVB_TEST_HOOKS $(CXXFLAGS) -Isrc -c -o $@ $<

$(TEST_BIN): $(CORE_OBJECTS) $(UNIT_OBJECT)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(CORE_OBJECTS) $(UNIT_OBJECT) $(LDLIBS)

$(UNIT_OBJECT): tests/unit_main.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

unit: $(TEST_BIN) stage-assets

hooks: $(HOOKS_BIN)

test: $(TARGET) $(TEST_BIN) stage-assets
	$(TEST_BIN)
	./tests/smoke.sh $(TARGET)

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
