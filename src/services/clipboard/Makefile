# Native clipboard service: vb-core-clipboard is ONE non-Qt binary
# (history store on SQLite, D-Bus service, Wayland data-control
# capture in a single poll loop). It hosts no window.
#
#   make                         build into ./build/{bin,obj}
#   make BUILD_DIR=...           build somewhere else (tests use a temp dir)
#   make metadata|fingerprint    print the update metadata/fingerprint
#   make clean                   remove this build directory

AR ?= ar
PKG_CONFIG ?= pkg-config
WAYLAND_SCANNER ?= wayland-scanner
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
include ../../build/deps.mk

DEP_CFLAGS := $(shell $(PKG_CONFIG) --cflags dbus-1 sqlite3 wayland-client libgit2 2>/dev/null)
DEP_LIBS := $(filter-out -lm,$(shell $(PKG_CONFIG) --libs dbus-1 sqlite3 wayland-client libgit2 2>/dev/null))

CXX ?= clang++
CXXFLAGS ?= -Os -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(DEP_CFLAGS) -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(DEP_LIBS)

COMPONENT_ID := services/clipboard
COMPONENT_PROTOCOL := 1
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 0
COMPONENT_EXECUTABLES := vb-core-clipboard
COMPONENT_LIBRARIES :=
COMPONENT_BUNDLE := clipboard
COMPONENT_BUNDLE_QML :=
COMPONENT_SOURCE_PATHS := . ../../lib/paths ../../lib/mediainfo
PKG_DEPS := dbus-1 sqlite3 wayland-client libgit2
PKG_DEPS_OPTIONAL := libmediainfo
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

include ../../build/component.mk

$(call vb_require_pkg_config,D-Bus$(vb_comma) SQLite$(vb_comma) Wayland and libgit2 development files,dbus-1 sqlite3 wayland-client libgit2,dbus sqlite wayland libgit2)
$(call vb_require_command,$(WAYLAND_SCANNER),wayland)

include ../../lib/paths/build.mk
include ../../lib/mediainfo/build.mk

TARGET := $(BIN_DIR)/vb-core-clipboard
SOURCES := src/main.cpp src/store.cpp src/probe.cpp src/worker.cpp
CORE_SOURCES := src/store.cpp src/probe.cpp src/worker.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/cb/%.o,$(SOURCES)) $(VB_PATHS_OBJECTS)
PROTO_DIR := $(OBJ_DIR)/proto
EXT_PROTO_H := $(PROTO_DIR)/ext-data-control-v1-client-protocol.h
EXT_PROTO_C := $(PROTO_DIR)/ext-data-control-v1-protocol.c
ZWLR_PROTO_H := $(PROTO_DIR)/wlr-data-control-unstable-v1-client-protocol.h
ZWLR_PROTO_C := $(PROTO_DIR)/wlr-data-control-unstable-v1-protocol.c
PROTO_OBJECTS := $(EXT_PROTO_C:.c=.o) $(ZWLR_PROTO_C:.c=.o)
DEPS := $(OBJECTS:.o=.d) $(PROTO_OBJECTS:.o=.d)

.PHONY: all clean test
.DEFAULT_GOAL := all

all: $(TARGET)

$(TARGET): $(OBJECTS) $(PROTO_OBJECTS) $(VB_MEDIAINFO_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -static-libstdc++ -static-libgcc -o $@ $(OBJECTS) $(PROTO_OBJECTS) $(VB_MEDIAINFO_LIBRARY) $(LDLIBS)

$(OBJ_DIR)/cb/%.o: src/%.cpp Makefile $(EXT_PROTO_H) $(ZWLR_PROTO_H)
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -I$(PROTO_DIR) -c -o $@ $<

$(EXT_PROTO_H): protocols/ext-data-control-v1.xml Makefile
	@mkdir -p $(@D)
	$(WAYLAND_SCANNER) client-header $< $@

$(EXT_PROTO_C): protocols/ext-data-control-v1.xml Makefile
	@mkdir -p $(@D)
	$(WAYLAND_SCANNER) private-code $< $@

$(ZWLR_PROTO_H): protocols/zwlr-data-control-v1.xml Makefile
	@mkdir -p $(@D)
	$(WAYLAND_SCANNER) client-header $< $@

$(ZWLR_PROTO_C): protocols/zwlr-data-control-v1.xml Makefile
	@mkdir -p $(@D)
	$(WAYLAND_SCANNER) private-code $< $@

$(PROTO_OBJECTS): $(OBJ_DIR)/proto/%.o: $(OBJ_DIR)/proto/%.c Makefile $(EXT_PROTO_H) $(ZWLR_PROTO_H)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) -c -o $@ $<

TEST_BIN := $(BUILD_DIR)/tests/clipboard-unit

UNIT_OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/cb/%.o,$(CORE_SOURCES)) $(VB_PATHS_OBJECTS)

$(TEST_BIN): $(UNIT_OBJECTS) $(OBJ_DIR)/cb/unit_main.o $(VB_MEDIAINFO_LIBRARY) Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(UNIT_OBJECTS) $(OBJ_DIR)/cb/unit_main.o $(VB_MEDIAINFO_LIBRARY) $(LDLIBS)

$(OBJ_DIR)/cb/unit_main.o: tests/unit_main.cpp src/store.h src/probe.h src/worker.h src/json.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -DCB_FIXTURES='"$(COMPONENT_DIR)/tests/fixtures"' -c -o $@ $<

test: $(TARGET) $(TEST_BIN)
	$(TEST_BIN)

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
