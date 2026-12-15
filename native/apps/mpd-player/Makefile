# Native MPD player component.
#
#   make                         build into ./build/{bin,lib,obj}
#   make BUILD_DIR=...          build somewhere else (tests use a temp dir)
#   make metadata|fingerprint   print the update metadata/fingerprint
#   make test                   build and run the unit binary
#   make clean                  remove this build directory

CXX ?= g++
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Network 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Network 2>/dev/null)

ifeq ($(strip $(QT_CFLAGS)),)
$(error Qt6 development files were not found. Install qt6-base and pkgconf)
endif

CXXFLAGS ?= -O2 -g -std=c++20 -Wall -Wextra -Wpedantic
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS)

COMPONENT_ID := apps/mpd-player
COMPONENT_PROTOCOL := 1
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_EXECUTABLES := vb-mpd-player
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := . ../../lib/ipc ../../lib/mediainfo ../../lib/image ../../lib/lyrics
PKG_DEPS := Qt6Core Qt6Network vips
PKG_DEPS_OPTIONAL := libmediainfo
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

# The IPC and MediaInfo archives are build inputs, not installed libraries.
# They live outside build/lib so two components that link them cannot stage
# the same payload; the staging step copies every file under lib/ into the
# generation.
LIB_DIR := $(BUILD_DIR)/static

include ../../build/component.mk
include ../../lib/ipc/build.mk
include ../../lib/mediainfo/build.mk
include ../../lib/image/build.mk
include ../../lib/lyrics/build.mk

TARGET := $(BIN_DIR)/vb-mpd-player
SOURCES := src/main.cpp src/mpdclient.cpp src/service.cpp src/library.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/mpd/%.o,$(SOURCES))
DEPS := $(OBJECTS:.o=.d)

.PHONY: all clean test
.DEFAULT_GOAL := all

all: $(TARGET)

$(TARGET): $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) $(LDLIBS)

$(OBJ_DIR)/mpd/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

TEST_BIN := $(BUILD_DIR)/tests/mpd-unit
UNIT_SOURCES := src/mpdclient.cpp src/service.cpp src/library.cpp
UNIT_OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/mpd/%.o,$(UNIT_SOURCES))

$(TEST_BIN): $(UNIT_OBJECTS) $(OBJ_DIR)/mpd/unit_main.o $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(UNIT_OBJECTS) $(OBJ_DIR)/mpd/unit_main.o $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) $(LDLIBS)

$(OBJ_DIR)/mpd/unit_main.o: tests/unit_main.cpp src/mpdclient.h src/service.h src/library.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

test: $(TEST_BIN)
	$(TEST_BIN)

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
