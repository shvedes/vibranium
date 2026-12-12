# Native file-manager component.
#
#   make                         build into ./build/{bin,lib,obj}
#   make BUILD_DIR=...          build somewhere else (tests use a temp dir)
#   make metadata|fingerprint   print the update metadata/fingerprint
#   make clean                  remove this build directory

CXX ?= g++
AR ?= ar
PKG_CONFIG ?= pkg-config
READELF ?= readelf
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core 2>/dev/null)
# FileManager1 is served by this same executable in --filemanager1 mode.
# QtDBus is optional like GIO below: without it the mode is unavailable
# and browsing works exactly as before.
QTDBUS_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6DBus 2>/dev/null)
QTDBUS_LIBS := $(shell $(PKG_CONFIG) --libs Qt6DBus 2>/dev/null)
QTDBUS_FOUND := $(shell $(PKG_CONFIG) --exists Qt6DBus 2>/dev/null && echo yes)
GIO_CFLAGS := $(shell $(PKG_CONFIG) --cflags gio-2.0 gio-unix-2.0 2>/dev/null)
GIO_LIBS := $(shell $(PKG_CONFIG) --libs gio-2.0 gio-unix-2.0 2>/dev/null)
CUPS_FOUND := $(shell $(PKG_CONFIG) --exists cups 2>/dev/null && echo yes)
ARCHIVE_FOUND := $(shell $(PKG_CONFIG) --exists libarchive 2>/dev/null && echo yes)
ARCHIVE_LZMA_FOUND := $(shell $(PKG_CONFIG) --exists 'liblzma >= 5.4' 2>/dev/null && echo yes)
ARCHIVE_ZIP_FOUND := $(shell $(PKG_CONFIG) --exists 'libzip >= 1.7' 2>/dev/null && echo yes)

# Resolve the runtime names from the development packages. Optional codecs
# load the matching ABI without needing the unversioned build symlinks.
shared_soname = $(shell LC_ALL=C $(READELF) -d "$$($(PKG_CONFIG) --variable=libdir $(1))/$(2).so" 2>/dev/null \
                        | sed -n 's/.*(SONAME).*\[\([^]]*\)\].*/\1/p')
THUMB_CPPFLAGS :=
ifeq ($(shell $(PKG_CONFIG) --exists vips && echo yes),yes)
VIPS_SONAME := $(call shared_soname,vips,libvips)
ifneq ($(VIPS_SONAME),)
THUMB_CPPFLAGS += $(shell $(PKG_CONFIG) --cflags vips) -DVB_VIPS_SONAME=\"$(VIPS_SONAME)\"
endif
endif
MEDIA_THUMB_DEPS := libffmpegthumbnailer libavformat libavutil
ifeq ($(shell $(PKG_CONFIG) --exists $(MEDIA_THUMB_DEPS) && echo yes),yes)
THUMBNAILER_SONAME := $(call shared_soname,libffmpegthumbnailer,libffmpegthumbnailer)
ifneq ($(THUMBNAILER_SONAME),)
THUMB_CPPFLAGS += $(shell $(PKG_CONFIG) --cflags $(MEDIA_THUMB_DEPS)) \
                  -DVB_THUMBNAILER_SONAME=\"$(THUMBNAILER_SONAME)\"
endif
endif

ifeq ($(strip $(QT_CFLAGS)),)
$(error Qt6Core development files were not found. Install qt6-base and pkgconf)
endif

ifneq ($(strip $(QTDBUS_CFLAGS)),)
CPPFLAGS += $(QTDBUS_CFLAGS) -DHAVE_QTDBUS=1
LDLIBS += $(QTDBUS_LIBS)
endif

CXXFLAGS ?= -O2 -g -std=c++20 -Wall -Wextra -Wpedantic
# Hardening that costs no measured runtime: stack canaries, full RELRO, immediate
# binding. _FORTIFY_SOURCE needs an optimized build; a sanitizer or -O0 build
# keeps its own configuration and the override is skipped.
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS)

# GVfs exposes MTP/phone mounts only through GIO. When its development files
# are available the backend lists them alongside block devices; the rest of
# the manager still builds and runs without GIO.
ifneq ($(strip $(GIO_CFLAGS)),)
CPPFLAGS += $(GIO_CFLAGS) -DHAVE_GIO=1
LDLIBS += $(GIO_LIBS)
endif

# MediaInfo lives in the shared native/lib/mediainfo archive (see its
# build.mk for the optional-dependency handling) and worker supervision in
# native/lib/worker. Both are linked into this executable below.

# Printing calls libcups through dlopen, so the runtime library stays an
# optional capability: the backend starts and browse works without it. The
# development package only contributes the headers and the compile-time
# declaration that the runtime table is wanted.
ifeq ($(CUPS_FOUND),yes)
CPPFLAGS += $(shell $(PKG_CONFIG) --cflags cups) -DHAVE_CUPS_API=1
LDLIBS += -ldl
endif

ifeq ($(ARCHIVE_FOUND),yes)
CPPFLAGS += $(shell $(PKG_CONFIG) --cflags libarchive) -DHAVE_LIBARCHIVE=1
LDLIBS += $(shell $(PKG_CONFIG) --libs libarchive)
ifeq ($(ARCHIVE_LZMA_FOUND),yes)
CPPFLAGS += $(shell $(PKG_CONFIG) --cflags liblzma) -DHAVE_ARCHIVE_LZMA=1
LDLIBS += $(shell $(PKG_CONFIG) --libs liblzma)
endif
ifeq ($(ARCHIVE_ZIP_FOUND),yes)
CPPFLAGS += $(shell $(PKG_CONFIG) --cflags libzip) -DHAVE_ARCHIVE_ZIP=1
LDLIBS += $(shell $(PKG_CONFIG) --libs libzip)
endif
endif

COMPONENT_ID := apps/file-manager
COMPONENT_PROTOCOL := 1
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_EXECUTABLES := vb-file-manager
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := . ../../lib/ipc ../../lib/mediainfo ../../lib/worker
PKG_DEPS := Qt6Core
PKG_DEPS_OPTIONAL := Qt6DBus gio-2.0 gio-unix-2.0 libmediainfo libarchive liblzma libzip vips cups \
                     $(MEDIA_THUMB_DEPS)
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS) $(THUMB_CPPFLAGS))

# The IPC, MediaInfo and worker archives are build inputs, not installed
# libraries. They live outside build/lib so two components that link them
# cannot stage the same payload; the staging step copies every file under
# lib/ into the generation.
LIB_DIR := $(BUILD_DIR)/static

include ../../build/component.mk
include ../../lib/ipc/build.mk
include ../../lib/mediainfo/build.mk
include ../../lib/worker/build.mk

TARGET := $(BIN_DIR)/vb-file-manager
SOURCES := src/main.cpp src/cancel.cpp src/controlservice.cpp src/dispatcher.cpp src/fsbackend.cpp \
           src/deviceservice.cpp src/fileentry.cpp src/filetree.cpp src/filestat.cpp \
           src/pathkey.cpp src/archiveservice.cpp src/applicationservice.cpp \
           src/remoteservice.cpp src/thumbnails.cpp src/thumbnaildecoder.cpp \
           src/bulkrename.cpp src/fileaccess.cpp src/protectednames.cpp \
           src/cupservice.cpp src/filemanager1service.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/fm/%.o,$(SOURCES))
DEPS := $(OBJECTS:.o=.d)
THUMB_FLAGS_FILE := $(OBJ_DIR)/fm/thumbnail-codecs.flags

.PHONY: all clean
.DEFAULT_GOAL := all

all: $(TARGET)

# The set of optional codecs can change between builds in the same directory.
ifneq ($(file <$(THUMB_FLAGS_FILE)),$(strip $(THUMB_CPPFLAGS)))
.PHONY: force-thumbnail-codecs
$(THUMB_FLAGS_FILE): force-thumbnail-codecs
endif

$(THUMB_FLAGS_FILE): Makefile
	@mkdir -p $(@D)
	@printf '%s\n' '$(strip $(THUMB_CPPFLAGS))' > "$@.tmp"
	@mv -f "$@.tmp" "$@"

$(OBJ_DIR)/fm/thumbnaildecoder.o: $(THUMB_FLAGS_FILE)
$(OBJ_DIR)/fm/thumbnaildecoder.o: CPPFLAGS += $(THUMB_CPPFLAGS)

# filemanager1service.cpp includes its moc output for the service and
# adaptor classes, following the media player's mpris pattern.
MOC := $(firstword $(wildcard /usr/lib/qt6/moc /usr/lib/qt6/libexec/moc /usr/lib/*/qt6/moc) moc)
FM1_MOC := $(OBJ_DIR)/fm/filemanager1service.moc
$(OBJ_DIR)/fm/filemanager1service.o: $(FM1_MOC)
$(OBJ_DIR)/fm/filemanager1service.o: CPPFLAGS += -I$(OBJ_DIR)/fm
$(FM1_MOC): src/filemanager1service.h Makefile
	@mkdir -p $(@D)
	$(MOC) -I$(COMPONENT_DIR)/src $(if $(QTDBUS_FOUND),-DHAVE_QTDBUS=1) $(shell $(PKG_CONFIG) --cflags Qt6DBus Qt6Core 2>/dev/null) $< -o $@

# The IPC, MediaInfo and worker archives are linked into the executable.
# Qt6Core and the optional system libraries stay dynamic; there is no
# private .so to find at runtime.
$(TARGET): $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_WORKER_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_WORKER_LIBRARY) $(LDLIBS)

$(OBJ_DIR)/fm/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
