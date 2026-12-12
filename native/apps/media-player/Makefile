# Native media-player component.
#
#   make                         build into ./build/{bin,lib,obj}
#   make BUILD_DIR=...          build somewhere else (tests use a temp dir)
#   make metadata|fingerprint   print the update metadata/fingerprint
#   make clean                  remove this build directory

CXX ?= g++
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6DBus 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Gui Qt6DBus 2>/dev/null)
AV_CFLAGS := $(shell $(PKG_CONFIG) --cflags libavformat libavcodec libswscale libavutil 2>/dev/null)
AV_LIBS := $(shell $(PKG_CONFIG) --libs libavformat libavcodec libswscale libavutil 2>/dev/null)
AV_FOUND := $(shell $(PKG_CONFIG) --exists libavformat libavcodec libswscale libavutil 2>/dev/null && echo yes)

ifeq ($(strip $(QT_CFLAGS)),)
$(error Qt6 development files were not found. Install qt6-base and pkgconf)
endif
ifeq ($(AV_FOUND),yes)
AV_CPPFLAGS := $(AV_CFLAGS)
LDLIBS_AV := $(AV_LIBS)
else
# The backend still builds and serves every non-preview command; preview
# jobs report "unavailable" from the worker probe. Package provisioning
# for the FFmpeg libraries is an installer concern (see ARCHITECTURE.md).
AV_CPPFLAGS :=
LDLIBS_AV :=
endif

CXXFLAGS ?= -O2 -g -std=c++20 -Wall -Wextra -Wpedantic
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) $(AV_CPPFLAGS) -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS) $(LDLIBS_AV)

COMPONENT_ID := apps/media-player
COMPONENT_PROTOCOL := 1
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_EXECUTABLES := vb-media-player
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := . ../../lib/ipc ../../lib/mediainfo ../../lib/worker ../../lib/image
PKG_DEPS := Qt6Core Qt6Gui Qt6DBus libavformat libavcodec libswscale libavutil vips
PKG_DEPS_OPTIONAL := libmediainfo
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

# The IPC, MediaInfo and worker archives are build inputs, not installed
# libraries. They live outside build/lib so two components that link them
# cannot stage the same payload; the staging step copies every file under
# lib/ into the generation.
LIB_DIR := $(BUILD_DIR)/static

include ../../build/component.mk
include ../../lib/ipc/build.mk
include ../../lib/mediainfo/build.mk
include ../../lib/worker/build.mk
include ../../lib/image/build.mk

TARGET := $(BIN_DIR)/vb-media-player
SOURCES := src/main.cpp src/dispatcher.cpp src/metadata.cpp \
           src/previewservice.cpp src/previewworker.cpp \
           src/exportservice.cpp src/imageworker.cpp src/imagery.cpp \
           src/mpris.cpp src/controlservice.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/mp/%.o,$(SOURCES))
DEPS := $(OBJECTS:.o=.d)

# mpris.cpp needs moc for the two adaptor classes.
MOC := $(firstword $(wildcard /usr/lib/qt6/moc /usr/lib/qt6/libexec/moc /usr/lib/*/qt6/moc) moc)
MPRIS_MOC := $(OBJ_DIR)/mp/mpris.moc
$(OBJ_DIR)/mp/mpris.o: $(MPRIS_MOC)
$(OBJ_DIR)/mp/mpris.o: CPPFLAGS += -I$(OBJ_DIR)/mp
$(MPRIS_MOC): src/mpris.h Makefile
	@mkdir -p $(@D)
	$(MOC) -I$(COMPONENT_DIR)/src $(shell $(PKG_CONFIG) --cflags Qt6DBus Qt6Core 2>/dev/null) $< -o $@

.PHONY: all clean
.DEFAULT_GOAL := all

all: $(TARGET)

$(TARGET): $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_WORKER_LIBRARY) $(VB_IMAGE_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_WORKER_LIBRARY) $(VB_IMAGE_LIBRARY) $(LDLIBS)

$(OBJ_DIR)/mp/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
