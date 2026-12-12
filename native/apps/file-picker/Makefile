# Native file-picker portal component.
#
#   make                         build into ./build/{bin,lib,obj}
#   make BUILD_DIR=...          build somewhere else (tests use a temp dir)
#   make metadata|fingerprint   print the update metadata/fingerprint
#   make clean                  remove this build directory
#
# This component is a D-Bus service, not a JSON-lines backend: it implements
# org.freedesktop.impl.portal.FileChooser for xdg-desktop-portal and talks
# to the shell over a private Unix socket (see ARCHITECTURE.md). There is no
# protocol probe for the same reason: validation checks the artifacts, the
# exported D-Bus name is exercised by the portal test suite instead.

CXX ?= g++
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6DBus Qt6Network 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6DBus Qt6Network 2>/dev/null)

ifeq ($(strip $(QT_CFLAGS)),)
$(error Qt6DBus/Qt6Network development files were not found. Install qt6-base and pkgconf)
endif

CXXFLAGS ?= -O2 -g -std=c++20 -Wall -Wextra -Wpedantic
# Hardening that costs no measured runtime, matching the other components.
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS)

COMPONENT_ID := apps/file-picker
COMPONENT_PROTOCOL := 0
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 0
COMPONENT_EXECUTABLES := vb-file-picker-portal
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := .
PKG_DEPS := Qt6Core Qt6DBus Qt6Network
PKG_DEPS_OPTIONAL :=
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

include ../../build/component.mk

TARGET := $(BIN_DIR)/vb-file-picker-portal
SOURCES := src/main.cpp src/portalservice.cpp src/portaloptions.cpp src/shellbridge.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/fp/%.o,$(SOURCES))
MOC_OBJECTS := $(OBJ_DIR)/fp/moc_portalservice.o $(OBJ_DIR)/fp/moc_shellbridge.o
DEPS := $(OBJECTS:.o=.d) $(MOC_OBJECTS:.o=.d)
# PATH's moc may be another Qt major version; prefer the Qt6 tools that
# ship with the development package we compiled against.
MOC ?= $(firstword $(wildcard $(shell qmake6 -query QT_INSTALL_LIBEXECS 2>/dev/null)/moc \
                        $(shell qmake6 -query QT_INSTALL_BINS 2>/dev/null)/moc \
                        /usr/lib/qt6/libexec/moc /usr/lib/qt6/moc) moc)

.PHONY: all clean
.DEFAULT_GOAL := all

all: $(TARGET)

$(TARGET): $(OBJECTS) $(MOC_OBJECTS)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(MOC_OBJECTS) $(LDLIBS)

$(OBJ_DIR)/fp/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(OBJ_DIR)/fp/moc_%.cpp: src/%.h Makefile
	@mkdir -p $(@D)
	$(MOC) $(QT_CFLAGS) -I$(COMPONENT_DIR)/src -o $@ $<

$(OBJ_DIR)/fp/moc_%.o: $(OBJ_DIR)/fp/moc_%.cpp Makefile
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
