# Native screenshot component: the one-shot vb-core-screenshot capture tool
# (direct wlr-screencopy, portal fallback, clipboard delivery).
#
#   make                         build into ./build/{bin,lib,obj}
#   make BUILD_DIR=...           build somewhere else (tests use a temp dir)
#   make metadata|fingerprint    print the update metadata/fingerprint
#   make clean                   remove this build directory
#
# The compiler defaults come from src/build/component.mk (clang unless the
# caller already chose one); this file intentionally sets no CXX/CC.
#
# Wayland client code is generated at build time with wayland-scanner: the
# pinned wlr-screencopy XML in protocols/ (the system ships no wlr XML) and
# the system xdg-shell XML (WaylandClient binds xdg_wm_base).

AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
WAYLAND_SCANNER ?= wayland-scanner
# PATH's moc may be another Qt major version; prefer the Qt6 tools.
MOC ?= $(firstword $(wildcard $(shell qmake6 -query QT_INSTALL_LIBEXECS 2>/dev/null)/moc \
                        $(shell qmake6 -query QT_INSTALL_BINS 2>/dev/null)/moc \
                        /usr/lib/qt6/libexec/moc /usr/lib/qt6/moc) moc)

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6DBus 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Gui Qt6DBus 2>/dev/null)
WL_CFLAGS := $(shell $(PKG_CONFIG) --cflags wayland-client 2>/dev/null)
WL_LIBS := $(shell $(PKG_CONFIG) --libs wayland-client 2>/dev/null)

ifeq ($(strip $(QT_CFLAGS)),)
$(error Qt6 development files were not found. Install qt6-base and pkgconf)
endif
ifeq ($(strip $(WL_LIBS)),)
$(error wayland-client development files were not found. Install wayland and pkgconf)
endif

CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
# Hardening that costs no measured runtime, matching the other components.
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) $(WL_CFLAGS) -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS) $(WL_LIBS)

COMPONENT_ID := tools/screenshot
COMPONENT_PROTOCOL := 1
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_PROBE_ARGV := --probe
COMPONENT_EXECUTABLES := vb-core-screenshot
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := . ../../lib/cli
PKG_DEPS := Qt6Core Qt6Gui Qt6DBus wayland-client
PKG_DEPS_OPTIONAL :=
# --version reports the component protocol as the component version.
CPPFLAGS += -DVB_SCREENSHOT_VERSION=$(COMPONENT_PROTOCOL)
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

include ../../build/component.mk
include ../../lib/cli/build.mk

TARGET := $(BIN_DIR)/vb-core-screenshot
GEN_DIR := $(OBJ_DIR)/gen
SOURCES := src/main.cpp src/common.cpp src/cli.cpp src/temp_workspace.cpp \
	src/shm_buffer.cpp src/wayland_client.cpp src/capture_direct.cpp \
	src/capture_portal.cpp src/portal_response_receiver.cpp src/annotate.cpp \
	src/deliver.cpp src/clipboard_offer.cpp src/shell_pick.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/ss/%.o,$(SOURCES))
MOC_OBJ := $(OBJ_DIR)/ss/moc_portal_response_receiver.o $(OBJ_DIR)/ss/moc_annotate.o
GEN_HEADERS := $(GEN_DIR)/wlr-screencopy-unstable-v1-client-protocol.h \
	$(GEN_DIR)/xdg-shell-client-protocol.h
GEN_OBJECTS := $(GEN_DIR)/wlr-screencopy-unstable-v1-protocol.o \
	$(GEN_DIR)/xdg-shell-protocol.o
DEPS := $(OBJECTS:.o=.d) $(MOC_OBJ:.o=.d)

XDG_SHELL_XML := /usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml
ifeq ($(wildcard $(XDG_SHELL_XML)),)
$(error xdg-shell.xml was not found at $(XDG_SHELL_XML). Install wayland-protocols)
endif

CPPFLAGS += -I$(GEN_DIR)

.PHONY: all clean
.DEFAULT_GOAL := all

all: $(TARGET)

$(TARGET): $(OBJECTS) $(MOC_OBJ) $(GEN_OBJECTS) $(VB_CLI_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(MOC_OBJ) $(GEN_OBJECTS) $(VB_CLI_LIBRARY) $(LDLIBS)

$(OBJ_DIR)/ss/%.o: src/%.cpp Makefile $(GEN_HEADERS)
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

$(OBJ_DIR)/ss/moc_portal_response_receiver.cpp: src/portal_response_receiver.h Makefile
	@mkdir -p $(@D)
	$(MOC) $(QT_CFLAGS) -Isrc $< -o $@

$(OBJ_DIR)/ss/moc_portal_response_receiver.o: $(OBJ_DIR)/ss/moc_portal_response_receiver.cpp Makefile $(GEN_HEADERS)
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

$(OBJ_DIR)/ss/moc_annotate.cpp: src/annotate.h Makefile
	@mkdir -p $(@D)
	$(MOC) $(QT_CFLAGS) -Isrc $< -o $@

$(OBJ_DIR)/ss/moc_annotate.o: $(OBJ_DIR)/ss/moc_annotate.cpp Makefile $(GEN_HEADERS)
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

$(GEN_DIR)/wlr-screencopy-unstable-v1-client-protocol.h \
$(GEN_DIR)/wlr-screencopy-unstable-v1-protocol.c: protocols/wlr-screencopy-unstable-v1.xml
	@mkdir -p $(@D)
	$(WAYLAND_SCANNER) client-header $< $(GEN_DIR)/wlr-screencopy-unstable-v1-client-protocol.h
	$(WAYLAND_SCANNER) private-code $< $(GEN_DIR)/wlr-screencopy-unstable-v1-protocol.c

$(GEN_DIR)/xdg-shell-client-protocol.h \
$(GEN_DIR)/xdg-shell-protocol.c: $(XDG_SHELL_XML)
	@mkdir -p $(@D)
	$(WAYLAND_SCANNER) client-header $< $(GEN_DIR)/xdg-shell-client-protocol.h
	$(WAYLAND_SCANNER) private-code $< $(GEN_DIR)/xdg-shell-protocol.c

$(GEN_DIR)/%.o: $(GEN_DIR)/%.c Makefile $(GEN_HEADERS)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) -O2 -c -o $@ $<

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
