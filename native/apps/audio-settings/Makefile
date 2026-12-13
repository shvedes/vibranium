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

CXX ?= g++
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6DBus 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6DBus 2>/dev/null)
PW_CFLAGS := $(shell $(PKG_CONFIG) --cflags libpipewire-0.3 libspa-0.2 2>/dev/null)
PW_LIBS := $(shell $(PKG_CONFIG) --libs libpipewire-0.3 libspa-0.2 2>/dev/null)
PW_FOUND := $(shell $(PKG_CONFIG) --exists libpipewire-0.3 libspa-0.2 2>/dev/null && echo yes)

ifeq ($(strip $(QT_CFLAGS)),)
$(error Qt6 development files were not found. Install qt6-base and pkgconf)
endif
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

CXXFLAGS ?= -O2 -g -std=c++20 -Wall -Wextra -Wpedantic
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
COMPONENT_EXECUTABLES := vb-audio-settings
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := . ../../lib/ipc
PKG_DEPS := Qt6Core Qt6DBus libpipewire-0.3 libspa-0.2
PKG_DEPS_OPTIONAL := wireplumber-0.5 libpulse
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

# The IPC archive is a build input, not an installed library. It lives outside
# build/lib so two components that link it cannot stage the same payload; the
# staging step copies every file under lib/ into the generation.
LIB_DIR := $(BUILD_DIR)/ipc

include ../../build/component.mk
include ../../lib/ipc/build.mk

TARGET := $(BIN_DIR)/vb-audio-settings
SOURCES := src/main.cpp src/service.cpp src/graph.cpp src/equalizer.cpp src/pairing.cpp
UNIT_SOURCES := src/equalizer.cpp src/pairing.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/as/%.o,$(SOURCES))
DEPS := $(OBJECTS:.o=.d)

.PHONY: all clean test
.DEFAULT_GOAL := all

all: $(TARGET)

$(TARGET): $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(LDLIBS)

$(OBJ_DIR)/as/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

TEST_BIN := $(BUILD_DIR)/tests/as-unit

# The unit binary links the same translation-unit objects the service
# binary is built from, so one make invocation that builds both (the
# test artifact preparation does) compiles each shared source once.
UNIT_OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/as/%.o,$(UNIT_SOURCES))

$(TEST_BIN): $(UNIT_OBJECTS) $(OBJ_DIR)/as/unit_main.o src/equalizer.h src/pairing.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(UNIT_OBJECTS) $(OBJ_DIR)/as/unit_main.o $(LDLIBS)

$(OBJ_DIR)/as/unit_main.o: tests/unit_main.cpp src/equalizer.h src/pairing.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

test: $(TEST_BIN)
	$(TEST_BIN)

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
