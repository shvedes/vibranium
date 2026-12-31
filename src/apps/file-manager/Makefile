# Native file-manager component.
#
#   make                         build into ./build/{bin,lib,obj}
#   make BUILD_DIR=...          build somewhere else (tests use a temp dir)
#   make metadata|fingerprint   print the update metadata/fingerprint
#   make clean                  remove this build directory

CXX ?= clang++
CC ?= clang
AR ?= ar
PKG_CONFIG ?= pkg-config
READELF ?= readelf
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
include ../../build/deps.mk

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6DBus 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6DBus 2>/dev/null)
GIO_CFLAGS := $(shell $(PKG_CONFIG) --cflags gio-2.0 gio-unix-2.0 2>/dev/null)
GIO_LIBS := $(shell $(PKG_CONFIG) --libs gio-2.0 gio-unix-2.0 2>/dev/null)
CUPS_FOUND := $(shell $(PKG_CONFIG) --exists cups 2>/dev/null && echo yes)
GIT_FOUND := $(shell $(PKG_CONFIG) --exists libgit2 2>/dev/null && echo yes)
ARCHIVE_FOUND := $(shell $(PKG_CONFIG) --exists libarchive 2>/dev/null && echo yes)
ARCHIVE_LZMA_FOUND := $(shell $(PKG_CONFIG) --exists 'liblzma >= 5.4' 2>/dev/null && echo yes)
ARCHIVE_ZIP_FOUND := $(shell $(PKG_CONFIG) --exists 'libzip >= 1.7' 2>/dev/null && echo yes)

THUMB_CPPFLAGS :=
MEDIA_THUMB_DEPS := libffmpegthumbnailer libavformat libavutil
ifeq ($(shell $(PKG_CONFIG) --exists $(MEDIA_THUMB_DEPS) && echo yes),yes)
THUMB_CPPFLAGS += $(shell $(PKG_CONFIG) --cflags $(MEDIA_THUMB_DEPS)) \
                  -DVB_HAVE_MEDIA_THUMBNAILER=1
LDLIBS += $(shell $(PKG_CONFIG) --libs $(MEDIA_THUMB_DEPS))
endif


CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
# Hardening that costs no measured runtime: stack canaries, full RELRO, immediate
# binding. _FORTIFY_SOURCE needs an optimized build; a sanitizer or -O0 build
# keeps its own configuration and the override is skipped.
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) $(GIO_CFLAGS) -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS) $(GIO_LIBS)

# MediaInfo lives in the shared src/lib/mediainfo archive (see its
# build.mk for the optional-dependency handling). It is linked into this
# executable below; worker supervision is no longer used (all lanes and
# thumbnail decoding run in-process).

# Printing is an optional build-time capability: when the CUPS development
# package is present the service calls libcups directly; otherwise it reports
# that the client library is unavailable.
ifeq ($(CUPS_FOUND),yes)
CPPFLAGS += $(shell $(PKG_CONFIG) --cflags cups) -DHAVE_CUPS=1
LDLIBS += $(shell $(PKG_CONFIG) --libs cups)
endif

# Repository details use libgit2 in-process, the same library the clipboard
# service links; without it folders still list and only the icon remains.
ifeq ($(GIT_FOUND),yes)
CPPFLAGS += $(shell $(PKG_CONFIG) --cflags libgit2) -DHAVE_LIBGIT2=1
LDLIBS += $(shell $(PKG_CONFIG) --libs libgit2)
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
COMPONENT_PROBE_ARGV := --probe
COMPONENT_EXECUTABLES := vb-app-file-manager
COMPONENT_BUNDLE := file-manager
COMPONENT_BUNDLE_QML := qml
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := . ../../lib/ipc ../../lib/mediainfo ../../lib/image ../../lib/host ../../lib/paths ../../lib/session ../../lib/portalclient ../../lib/daemonclient
PKG_DEPS := Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6Network Qt6Concurrent Qt6DBus gio-2.0 gio-unix-2.0 libmediainfo vips
PKG_DEPS_OPTIONAL := libarchive liblzma libzip cups libgit2 \
                     $(MEDIA_THUMB_DEPS)
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS) $(THUMB_CPPFLAGS))

# The IPC and MediaInfo archives are build inputs, not installed
# libraries. They live outside build/lib so two components that link them
# cannot stage the same payload; the staging step copies every file under
# lib/ into the generation.
LIB_DIR := $(BUILD_DIR)/static

include ../../build/component.mk

$(call vb_require_pkg_config,Qt6 development files for the application and the shared host library,Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent,qt6-base qt6-declarative)
$(call vb_require_pkg_config,GIO$(vb_comma) systemd and PulseAudio development files for the shared host library,gio-2.0 gio-unix-2.0 libsystemd libpulse,glib2 systemd-libs libpulse)
$(call vb_require_pkg_config,libmediainfo development files for media metadata,libmediainfo,libmediainfo)
$(call vb_require_pkg_config,libvips development files for the shared image library,vips,libvips)

include ../../lib/ipc/build.mk
include ../../lib/mediainfo/build.mk
include ../../lib/image/build.mk
include ../../lib/host/build.mk
include ../../lib/session/build.mk

TARGET := $(BIN_DIR)/vb-app-file-manager
SOURCES := src/backend_main.cpp src/cancel.cpp src/dispatcher.cpp src/fsbackend.cpp \
           src/listing.cpp src/statops.cpp src/deviceservice.cpp \
           src/deviceservice_udisks.cpp src/deviceservice_health.cpp \
           src/deviceservice_health_attributes.cpp src/deviceservice_network.cpp \
           src/deviceservice_admin.cpp src/deviceservice_admin_mutations.cpp \
           src/deviceservice_admin_entries.cpp src/deviceservice_admin_reads.cpp \
           src/deviceservice_mountpoint.cpp src/deviceservice_mountpoint_systemd.cpp \
           src/deviceservice_mountpoint_ops.cpp \
           src/fileentry.cpp src/gitservice.cpp src/filetree.cpp src/filestat.cpp \
           src/pathkey.cpp src/archiveservice.cpp src/applicationservice.cpp \
           src/templateservice.cpp \
           src/remoteservice.cpp src/thumbnails.cpp src/thumbnaildecoder.cpp \
           src/thumbnailrunner.cpp src/bulkrename.cpp src/fileaccess.cpp \
           src/protectednames.cpp src/cupservice.cpp src/udiskswatcher.cpp \
           src/viewproperties.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/fm/%.o,$(SOURCES))
DEPS := $(OBJECTS:.o=.d)
THUMB_FLAGS_FILE := $(OBJ_DIR)/fm/thumbnail-codecs.flags

.PHONY: all clean
.DEFAULT_GOAL := all

APP_QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Gui Qt6Qml Qt6Quick Qt6Network Qt6Concurrent 2>/dev/null)
APP_QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Gui Qt6Qml Qt6Quick Qt6Network Qt6Concurrent 2>/dev/null)
# The host/session archives compile against Gui/Qml headers; the
# worker objects simply gain unused include paths.
CPPFLAGS += $(APP_QT_CFLAGS)

# GUI application: links the in-process backend, the static
# host/session archives plus the portal and daemon clients. The
# FileManager1 service lives in the GUI process.
APP_SOURCES := app/main.cpp app/filemanagerbridge.cpp app/filemanagerservice.cpp \
               app/filemanagerbackendbridge.cpp
APP_OBJECTS := $(patsubst app/%.cpp,$(OBJ_DIR)/fmapp/%.o,$(APP_SOURCES))
BRIDGE_MOC := $(OBJ_DIR)/fmapp/moc_filemanagerbridge.cpp
BRIDGE_MOC_OBJ := $(OBJ_DIR)/fmapp/moc_filemanagerbridge.o
BACKEND_MOC := $(OBJ_DIR)/fmapp/moc_filemanagerbackendbridge.cpp
BACKEND_MOC_OBJ := $(OBJ_DIR)/fmapp/moc_filemanagerbackendbridge.o
FM1_MOC_APP := $(OBJ_DIR)/fmapp/filemanagerservice.moc
APP_DEPS := $(APP_OBJECTS:.o=.d) $(BRIDGE_MOC_OBJ:.o=.d) $(BACKEND_MOC_OBJ:.o=.d)

STAGE_QML := $(BUILD_DIR)/qml
COMMON_QML := $(NATIVE_ROOT)/../src/ui-kit/Vibranium/Common

.PHONY: stage-qml
all: $(TARGET) stage-qml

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

MOC := $(firstword $(wildcard /usr/lib/qt6/moc /usr/lib/qt6/libexec/moc /usr/lib/*/qt6/moc) moc)

# The IPC and MediaInfo archives are linked into the executable.
# Qt6Core and the optional system libraries stay dynamic; there is no
# private .so to find at runtime.
$(TARGET): $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(APP_OBJECTS) $(BRIDGE_MOC_OBJ) $(BACKEND_MOC_OBJ) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(APP_OBJECTS) $(BRIDGE_MOC_OBJ) $(BACKEND_MOC_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) $(APP_QT_LIBS) $(LDLIBS)

$(OBJ_DIR)/fm/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

UDISKS_MOC := $(OBJ_DIR)/fm/udiskswatcher.moc
$(OBJ_DIR)/fm/udiskswatcher.o: $(UDISKS_MOC)
$(OBJ_DIR)/fm/udiskswatcher.o: CPPFLAGS += -I$(OBJ_DIR)/fm
$(UDISKS_MOC): src/udiskswatcher.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Isrc $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6DBus 2>/dev/null) $< -o $@


$(OBJ_DIR)/fmapp/%.o: app/%.cpp app/filemanagerbridge.h app/filemanagerservice.h app/filemanagerbackendbridge.h Makefile $(FM1_MOC_APP)
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(APP_QT_CFLAGS) $(CXXFLAGS) -I$(OBJ_DIR)/fmapp -c -o $@ $<

$(BRIDGE_MOC): app/filemanagerbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $(APP_QT_CFLAGS) $< -o $@

$(BRIDGE_MOC_OBJ): $(BRIDGE_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(APP_QT_CFLAGS) $(CXXFLAGS) -c -o $@ $<

$(BACKEND_MOC): app/filemanagerbackendbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $(APP_QT_CFLAGS) $< -o $@

$(BACKEND_MOC_OBJ): $(BACKEND_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(APP_QT_CFLAGS) $(CXXFLAGS) -c -o $@ $<

$(FM1_MOC_APP): app/filemanagerservice.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(shell $(PKG_CONFIG) --cflags Qt6DBus Qt6Core 2>/dev/null) $< -o $@

# Dev-tree mirror of the bundle layout vb-native stages.
stage-qml:
	@mkdir -p $(STAGE_QML)/Vibranium
	rm -rf $(STAGE_QML)/FileManager $(STAGE_QML)/Vibranium/Common
	cp -a $(COMPONENT_DIR)/qml/FileManager $(STAGE_QML)/FileManager
	cp -a $(COMMON_QML) $(STAGE_QML)/Vibranium/Common

# Test-only stdio backend harness: speaks the original JSON-lines protocol so
# the stdio suites keep working without shipping transport code in the app.
HARNESS_BIN := $(BUILD_DIR)/tests/file-manager-backend-harness
HARNESS_OBJ := $(OBJ_DIR)/fm/backend_harness.o

$(HARNESS_OBJ): tests/backend_harness.cpp src/dispatcher.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

$(HARNESS_BIN): $(OBJECTS) $(HARNESS_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_PATHS_OBJECTS) Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(HARNESS_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_MEDIAINFO_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_PATHS_OBJECTS) $(LDLIBS)

.PHONY: backend-harness
backend-harness: $(HARNESS_BIN)

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
-include $(APP_DEPS)
