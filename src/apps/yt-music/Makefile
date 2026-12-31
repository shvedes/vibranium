# Native YouTube Music component: the standalone GUI
# (vb-app-yt-music, org.vibranium.YtMusic) hosting the moved shell QML
# under the plain Qt host, with the Service in-process (MPRIS/tray
# inside it). Protocol 1 JSON Lines IPC stays on stdin/stdout for the
# test backend harness; there is no socket server.
#
#   make                         build into ./build/{bin,lib,obj}
#   make BUILD_DIR=...          build somewhere else (tests use a temp dir)
#   make metadata|fingerprint   print the update metadata/fingerprint
#   make test                   build and run the unit binary
#   make clean                  remove this build directory
#
# The backend is a demand-started session service: FFmpeg demux/decode
# on one worker thread, native PipeWire output on its own loop, JSON
# Lines IPC on stdin/stdout. PipeWire is a build-time optional (like
# audio-settings): without it the backend still builds and serves its
# protocol with the paced null sink.

CXX ?= clang++
CC ?= clang
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
include ../../build/deps.mk

QT_PACKAGES := Qt6Core Qt6Network Qt6DBus Qt6Gui Qt6Svg
QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags $(QT_PACKAGES) 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs $(QT_PACKAGES) 2>/dev/null)
FF_CFLAGS := $(shell $(PKG_CONFIG) --cflags libavformat libavcodec libswresample libavutil 2>/dev/null)
FF_LIBS := $(shell $(PKG_CONFIG) --libs libavformat libavcodec libswresample libavutil 2>/dev/null)
PW_CFLAGS := $(shell $(PKG_CONFIG) --cflags libpipewire-0.3 libspa-0.2 2>/dev/null)
PW_LIBS := $(shell $(PKG_CONFIG) --libs libpipewire-0.3 libspa-0.2 2>/dev/null)
PW_FOUND := $(shell $(PKG_CONFIG) --exists libpipewire-0.3 libspa-0.2 2>/dev/null && echo yes)
SQLITE_LIBS := $(shell $(PKG_CONFIG) --libs sqlite3 2>/dev/null)

FF_FOUND := $(shell $(PKG_CONFIG) --exists libavformat libavcodec libswresample libavutil 2>/dev/null && echo yes)
ifeq ($(PW_FOUND),yes)
PW_CPPFLAGS := $(PW_CFLAGS) -DVB_YT_HAVE_PIPEWIRE
LDLIBS_PW := $(PW_LIBS)
else
PW_CPPFLAGS :=
LDLIBS_PW :=
endif

CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) $(FF_CFLAGS) $(PW_CPPFLAGS) -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS) $(FF_LIBS) $(LDLIBS_PW) $(SQLITE_LIBS) -lpthread

COMPONENT_ID := apps/yt-music
COMPONENT_PROTOCOL := 1
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_PROBE_ARGV := --probe
COMPONENT_EXECUTABLES := vb-app-yt-music
COMPONENT_BUNDLE := yt-music
COMPONENT_BUNDLE_QML := qml
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := . ../../lib/ipc ../../lib/image ../../lib/lyrics ../../lib/host ../../lib/paths ../../lib/session ../../lib/portalclient ../../lib/daemonclient
PKG_DEPS := $(QT_PACKAGES) libavformat libavcodec libswresample libavutil sqlite3 vips
PKG_DEPS_OPTIONAL := libpipewire-0.3 libspa-0.2
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

LIB_DIR := $(BUILD_DIR)/static

include ../../build/component.mk

$(call vb_require_pkg_config,Qt6 development files for the application and the shared host library,Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent Qt6Svg,qt6-base qt6-declarative qt6-svg)
$(call vb_require_pkg_config,GIO$(vb_comma) systemd and PulseAudio development files for the shared host library,gio-2.0 gio-unix-2.0 libsystemd libpulse,glib2 systemd-libs libpulse)
$(call vb_require_pkg_config,FFmpeg development files for audio decoding,libavformat libavcodec libswresample libavutil,ffmpeg)
$(call vb_require_pkg_config,SQLite development files for the track cache,sqlite3,sqlite)
$(call vb_require_pkg_config,libvips development files for the shared image library,vips,libvips)

include ../../lib/ipc/build.mk
include ../../lib/image/build.mk
include ../../lib/lyrics/build.mk
include ../../lib/host/build.mk
include ../../lib/session/build.mk

MOC := $(firstword $(wildcard /usr/lib/qt6/moc /usr/lib/qt6/libexec/moc /usr/lib/*/qt6/moc) moc)
RCC := $(firstword $(wildcard /usr/lib/qt6/rcc /usr/lib/qt6/libexec/rcc /usr/lib/*/qt6/rcc) rcc)
MOC_HEADERS := src/playback.h src/mpris.h src/tray.h src/service.h src/track_cache.h src/local_library.h src/shell_settings.h src/http.h src/artwork.h src/provider.h \
	src/lyrics_worker.h src/downloads.h src/lyrics_manager.h src/account.h src/secretstore.h
MOC_SOURCES := $(patsubst src/%.h,$(OBJ_DIR)/ytmoc/moc_%.cpp,$(MOC_HEADERS))

TARGET := $(BIN_DIR)/vb-app-yt-music
SOURCES := src/service.cpp src/service_transport.cpp src/service_downloads.cpp src/service_library.cpp src/service_reads.cpp src/service_settings.cpp \
	src/backendtypes.cpp src/playback.cpp src/decoder.cpp src/readahead.cpp src/mediahttp.cpp src/album_discs.cpp \
	src/pipewireout.cpp src/provider.cpp src/innertube.cpp src/innertube_player.cpp src/innertube_write.cpp src/actions.cpp src/artwork_source.cpp src/http.cpp src/networkfamily.cpp src/artwork.cpp \
	src/store.cpp src/mpris.cpp src/discord_presence.cpp src/tray.cpp src/lyrics_worker.cpp src/remux.cpp \
	src/downloads.cpp src/lyrics_manager.cpp src/account.cpp src/secretstore.cpp src/track_cache.cpp src/local_library.cpp src/shell_settings.cpp \
	src/decipher.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/yt/%.o,$(SOURCES)) \
	$(patsubst $(OBJ_DIR)/ytmoc/%.cpp,$(OBJ_DIR)/ytmoc/%.o,$(MOC_SOURCES)) \
	$(OBJ_DIR)/yt/qrc_tray.o $(OBJ_DIR)/yt/qrc_decipher.o
DEPS := $(OBJECTS:.o=.d)

.PHONY: all clean test stage-qml backend-harness transport-test
.DEFAULT_GOAL := all

APP_QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
APP_QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
# The host/session archives compile against Gui/Qml headers; the
# daemon objects simply gain unused include paths.
CPPFLAGS += $(APP_QT_CFLAGS)

# GUI application: host/session archives plus portal and
# daemon clients, the same set the other apps link.
APP_SOURCES := app/main.cpp app/ytbridge.cpp app/ytmusicbackendbridge.cpp \
	app/ytmusicsocket.cpp app/ytmusicpaths.cpp app/ytmusicowner.cpp
APP_OBJECTS := $(patsubst app/%.cpp,$(OBJ_DIR)/ytapp/%.o,$(APP_SOURCES))
BRIDGE_MOC := $(OBJ_DIR)/ytapp/moc_ytbridge.cpp
BRIDGE_MOC_OBJ := $(OBJ_DIR)/ytapp/moc_ytbridge.o
BACKEND_MOC := $(OBJ_DIR)/ytapp/moc_ytmusicbackendbridge.cpp
BACKEND_MOC_OBJ := $(OBJ_DIR)/ytapp/moc_ytmusicbackendbridge.o
APP_DEPS := $(APP_OBJECTS:.o=.d) $(BRIDGE_MOC_OBJ:.o=.d) $(BACKEND_MOC_OBJ:.o=.d)

STAGE_QML := $(BUILD_DIR)/qml
COMMON_QML := $(NATIVE_ROOT)/../src/ui-kit/Vibranium/Common

all: $(TARGET) stage-qml

$(TARGET): $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) Makefile $(MOC_SOURCES) $(APP_OBJECTS) $(BRIDGE_MOC_OBJ) $(BACKEND_MOC_OBJ) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(APP_OBJECTS) $(BRIDGE_MOC_OBJ) $(BACKEND_MOC_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) $(APP_QT_LIBS) -ldl $(LDLIBS)


$(OBJ_DIR)/ytapp/ytmusicowner.o: app/ytmusicowner.cpp app/ytmusicowner.h app/ytmusicpaths.h app/ytmusicsocket.h app/ytbridge.h src/service.h src/provider.h src/backendtypes.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -Iapp -I../../lib/host/include -I../../lib/session/include -I../../lib/portalclient/include -I../../lib/daemonclient/include -c -o $@ $<

$(OBJ_DIR)/ytapp/%.o: app/%.cpp app/ytbridge.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -Iapp -I../../lib/host/include -I../../lib/session/include -I../../lib/portalclient/include -I../../lib/daemonclient/include -c -o $@ $<

$(BRIDGE_MOC): app/ytbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $(APP_QT_CFLAGS) $< -o $@

$(BRIDGE_MOC_OBJ): $(BRIDGE_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(BACKEND_MOC): app/ytmusicbackendbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $(APP_QT_CFLAGS) $< -o $@

$(BACKEND_MOC_OBJ): $(BACKEND_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

# Dev-tree mirror of the bundle layout vb-native stages.
stage-qml:
	@mkdir -p $(STAGE_QML)/Vibranium
	rm -rf $(STAGE_QML)/YtMusic $(STAGE_QML)/Vibranium/Common
	cp -a $(COMPONENT_DIR)/qml/YtMusic $(STAGE_QML)/YtMusic
	cp -a $(COMMON_QML) $(STAGE_QML)/Vibranium/Common

$(OBJ_DIR)/yt/artwork.o: CPPFLAGS += $(VB_IMAGE_PKG_CFLAGS)

$(OBJ_DIR)/yt/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(OBJ_DIR)/ytmoc/moc_%.cpp: src/%.h Makefile
	@mkdir -p $(@D)
	$(MOC) -I$(COMPONENT_DIR)/src $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Network Qt6DBus 2>/dev/null) $< -o $@

$(OBJ_DIR)/ytmoc/moc_%.o: $(OBJ_DIR)/ytmoc/moc_%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(OBJ_DIR)/yt/qrc_tray.cpp: assets/tray.qrc $(wildcard assets/*.svg) Makefile
	@mkdir -p $(@D)
	$(RCC) --name tray $< -o $@

$(OBJ_DIR)/yt/qrc_tray.o: $(OBJ_DIR)/yt/qrc_tray.cpp
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(OBJ_DIR)/yt/qrc_decipher.cpp: assets/decipher.qrc assets/decipher_solver.js Makefile
	@mkdir -p $(@D)
	$(RCC) --name decipher $< -o $@

$(OBJ_DIR)/yt/qrc_decipher.o: $(OBJ_DIR)/yt/qrc_decipher.cpp
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(OBJ_DIR)/yt/%.o: $(MOC_SOURCES)

HARNESS_BIN := $(BUILD_DIR)/tests/yt-music-backend-harness
HARNESS_OBJ := $(OBJ_DIR)/yt/backend_harness.o

$(HARNESS_OBJ): tests/backend_harness.cpp src/service.h src/tray.h src/provider.h src/backendtypes.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

$(HARNESS_BIN): $(OBJECTS) $(HARNESS_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) $(VB_PATHS_OBJECTS) Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(HARNESS_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) $(VB_PATHS_OBJECTS) $(APP_QT_LIBS) $(LDLIBS)

backend-harness: $(HARNESS_BIN)

TRANSPORT_BIN := $(BUILD_DIR)/tests/yt-transport
TRANSPORT_OBJ := $(OBJ_DIR)/ytapp/ytmusicsocket.o
TRANSPORT_MAIN_OBJ := $(OBJ_DIR)/ytapp/transport_main.o
$(TRANSPORT_MAIN_OBJ): tests/transport_main.cpp app/ytmusicsocket.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Iapp -c -o $@ $<

$(TRANSPORT_BIN): $(TRANSPORT_MAIN_OBJ) $(TRANSPORT_OBJ) Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(TRANSPORT_MAIN_OBJ) $(TRANSPORT_OBJ) $(shell $(PKG_CONFIG) --libs Qt6Network Qt6Core) -lpthread

transport-test: $(TRANSPORT_BIN)
	$(TRANSPORT_BIN)

TEST_BIN := $(BUILD_DIR)/tests/yt-unit
UNIT_SOURCES := src/queue.h src/ring.h src/playback.cpp src/decoder.cpp src/readahead.cpp src/mediahttp.cpp src/pipewireout.cpp \
	src/innertube.cpp src/innertube_player.cpp src/innertube_write.cpp src/actions.cpp src/artwork_source.cpp src/provider.cpp src/http.cpp src/networkfamily.cpp src/downloads.cpp src/backendtypes.cpp
UNIT_OBJECTS := $(OBJ_DIR)/yt/backendtypes.o $(OBJ_DIR)/yt/playback.o $(OBJ_DIR)/yt/decoder.o $(OBJ_DIR)/yt/readahead.o $(OBJ_DIR)/yt/mediahttp.o $(OBJ_DIR)/yt/album_discs.o $(OBJ_DIR)/yt/pipewireout.o \
	$(OBJ_DIR)/yt/innertube.o $(OBJ_DIR)/yt/innertube_player.o $(OBJ_DIR)/yt/innertube_write.o $(OBJ_DIR)/yt/actions.o $(OBJ_DIR)/yt/artwork_source.o $(OBJ_DIR)/yt/shell_settings.o $(OBJ_DIR)/ytmoc/moc_shell_settings.o $(OBJ_DIR)/yt/provider.o $(OBJ_DIR)/yt/http.o \
	$(OBJ_DIR)/yt/networkfamily.o $(OBJ_DIR)/yt/remux.o $(OBJ_DIR)/yt/lyrics_worker.o $(OBJ_DIR)/yt/downloads.o $(OBJ_DIR)/yt/account.o \
	$(OBJ_DIR)/yt/secretstore.o $(OBJ_DIR)/yt/lyrics_manager.o $(OBJ_DIR)/ytmoc/moc_lyrics_worker.o $(OBJ_DIR)/ytmoc/moc_lyrics_manager.o \
	$(OBJ_DIR)/ytmoc/moc_playback.o $(OBJ_DIR)/ytmoc/moc_provider.o $(OBJ_DIR)/ytmoc/moc_http.o \
	$(OBJ_DIR)/ytmoc/moc_downloads.o $(OBJ_DIR)/ytmoc/moc_account.o $(OBJ_DIR)/ytmoc/moc_secretstore.o \
	$(OBJ_DIR)/yt/decipher.o $(OBJ_DIR)/yt/qrc_decipher.o \

$(TEST_BIN): $(UNIT_OBJECTS) $(OBJ_DIR)/yt/unit_main.o $(VB_NATIVE_IPC_LIBRARY) $(VB_LYRICS_LIBRARY) $(VB_PATHS_OBJECTS) Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(UNIT_OBJECTS) $(OBJ_DIR)/yt/unit_main.o $(VB_NATIVE_IPC_LIBRARY) $(VB_LYRICS_LIBRARY) $(VB_PATHS_OBJECTS) $(APP_QT_LIBS) $(LDLIBS)

$(OBJ_DIR)/yt/unit_main.o: tests/unit_main.cpp src/domain.h src/queue.h src/ring.h src/playback.h \
	src/innertube.h src/innertube_player.h src/innertube_client.h src/provider.h src/backendtypes.h src/downloads.h \
	src/account.h src/secretstore.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -DVB_YT_FIXTURE_DIR='"$(COMPONENT_DIR)/fixtures"' -c -o $@ $<

test: $(TEST_BIN)
	$(TEST_BIN)

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)

.PHONY: live-acceptance

live-acceptance:
	@if [ "$$VB_YT_LIVE_ACCEPT" != "1" ]; then echo "refusing: set VB_YT_LIVE_ACCEPT=1 (live network + private PipeWire graph; never in default suites)"; exit 2; fi
	python3 tests/live_acceptance.py
-include $(APP_DEPS)
