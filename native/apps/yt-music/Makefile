# Native YouTube Music component.
#
#   make                         build into ./build/{bin,lib,obj}
#   make BUILD_DIR=...          build somewhere else (tests use a temp dir)
#   make metadata|fingerprint   print the update metadata/fingerprint
#   make test                   build and run the unit binary
#   make clean                  remove this build directory
#
# The backend is a demand-started session service: FFmpeg demux/decode
# on one worker thread, native PipeWire output on its own loop, JSON
# Lines IPC on stdin/stdout plus a private Unix socket. PipeWire is a
# build-time optional (like audio-settings): without it the backend
# still builds and serves its protocol with the paced null sink.

CXX ?= g++
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build

QT_PACKAGES := Qt6Core Qt6Network Qt6DBus Qt6Gui Qt6Svg
QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags $(QT_PACKAGES) 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs $(QT_PACKAGES) 2>/dev/null)
FF_CFLAGS := $(shell $(PKG_CONFIG) --cflags libavformat libavcodec libswresample libavutil 2>/dev/null)
FF_LIBS := $(shell $(PKG_CONFIG) --libs libavformat libavcodec libswresample libavutil 2>/dev/null)
PW_CFLAGS := $(shell $(PKG_CONFIG) --cflags libpipewire-0.3 libspa-0.2 2>/dev/null)
PW_LIBS := $(shell $(PKG_CONFIG) --libs libpipewire-0.3 libspa-0.2 2>/dev/null)
PW_FOUND := $(shell $(PKG_CONFIG) --exists libpipewire-0.3 libspa-0.2 2>/dev/null && echo yes)
SQLITE_LIBS := $(shell $(PKG_CONFIG) --libs sqlite3 2>/dev/null)

ifeq ($(strip $(QT_CFLAGS)),)
$(error Qt6 development files were not found. Install qt6-base, qt6-svg and pkgconf)
endif
FF_FOUND := $(shell $(PKG_CONFIG) --exists libavformat libavcodec libswresample libavutil 2>/dev/null && echo yes)
ifeq ($(FF_FOUND),)
$(error FFmpeg development files were not found. Install ffmpeg-devel and pkgconf)
endif
ifeq ($(PW_FOUND),yes)
PW_CPPFLAGS := $(PW_CFLAGS) -DVB_YT_HAVE_PIPEWIRE
LDLIBS_PW := $(PW_LIBS)
else
PW_CPPFLAGS :=
LDLIBS_PW :=
endif

CXXFLAGS ?= -O2 -g -std=c++20 -Wall -Wextra -Wpedantic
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
COMPONENT_EXECUTABLES := vb-yt-music
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := . ../../lib/ipc ../../lib/image ../../lib/lyrics
PKG_DEPS := $(QT_PACKAGES) libavformat libavcodec libswresample libavutil sqlite3 vips
PKG_DEPS_OPTIONAL := libpipewire-0.3 libspa-0.2
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

LIB_DIR := $(BUILD_DIR)/static

include ../../build/component.mk
include ../../lib/ipc/build.mk
include ../../lib/image/build.mk
include ../../lib/lyrics/build.mk

MOC := $(firstword $(wildcard /usr/lib/qt6/moc /usr/lib/qt6/libexec/moc /usr/lib/*/qt6/moc) moc)
RCC := $(firstword $(wildcard /usr/lib/qt6/rcc /usr/lib/qt6/libexec/rcc /usr/lib/*/qt6/rcc) rcc)
MOC_HEADERS := src/playback.h src/mpris.h src/tray.h src/service.h src/track_cache.h src/local_library.h src/shell_settings.h src/http.h src/artwork.h src/provider.h \
	src/lyrics_worker.h src/downloads.h src/lyrics_manager.h src/account.h src/secretstore.h
MOC_SOURCES := $(patsubst src/%.h,$(OBJ_DIR)/ytmoc/moc_%.cpp,$(MOC_HEADERS))

TARGET := $(BIN_DIR)/vb-yt-music
SOURCES := src/main.cpp src/service.cpp src/playback.cpp src/decoder.cpp src/readahead.cpp src/mediahttp.cpp src/album_discs.cpp \
	src/pipewireout.cpp src/provider.cpp src/innertube.cpp src/innertube_player.cpp src/innertube_write.cpp src/actions.cpp src/artwork_source.cpp src/http.cpp src/artwork.cpp \
	src/store.cpp src/mpris.cpp src/discord_presence.cpp src/tray.cpp src/lyrics_worker.cpp src/remux.cpp \
	src/downloads.cpp src/lyrics_manager.cpp src/account.cpp src/secretstore.cpp src/track_cache.cpp src/local_library.cpp src/shell_settings.cpp src/session_scope.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/yt/%.o,$(SOURCES)) \
	$(patsubst $(OBJ_DIR)/ytmoc/%.cpp,$(OBJ_DIR)/ytmoc/%.o,$(MOC_SOURCES)) \
	$(OBJ_DIR)/yt/qrc_tray.o
DEPS := $(OBJECTS:.o=.d)

.PHONY: all clean test
.DEFAULT_GOAL := all

all: $(TARGET)

$(TARGET): $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) Makefile $(MOC_SOURCES)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(VB_IMAGE_LIBRARY) $(VB_LYRICS_LIBRARY) $(LDLIBS)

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

$(OBJ_DIR)/yt/%.o: $(MOC_SOURCES)

TEST_BIN := $(BUILD_DIR)/tests/yt-unit
UNIT_SOURCES := src/queue.h src/ring.h src/playback.cpp src/decoder.cpp src/readahead.cpp src/mediahttp.cpp src/pipewireout.cpp \
	src/innertube.cpp src/innertube_player.cpp src/innertube_write.cpp src/actions.cpp src/artwork_source.cpp src/provider.cpp src/http.cpp src/downloads.cpp
UNIT_OBJECTS := $(OBJ_DIR)/yt/playback.o $(OBJ_DIR)/yt/decoder.o $(OBJ_DIR)/yt/readahead.o $(OBJ_DIR)/yt/mediahttp.o $(OBJ_DIR)/yt/album_discs.o $(OBJ_DIR)/yt/pipewireout.o \
	$(OBJ_DIR)/yt/innertube.o $(OBJ_DIR)/yt/innertube_player.o $(OBJ_DIR)/yt/innertube_write.o $(OBJ_DIR)/yt/actions.o $(OBJ_DIR)/yt/artwork_source.o $(OBJ_DIR)/yt/shell_settings.o $(OBJ_DIR)/ytmoc/moc_shell_settings.o $(OBJ_DIR)/yt/provider.o $(OBJ_DIR)/yt/http.o \
	$(OBJ_DIR)/yt/remux.o $(OBJ_DIR)/yt/lyrics_worker.o $(OBJ_DIR)/yt/downloads.o $(OBJ_DIR)/yt/account.o \
	$(OBJ_DIR)/yt/secretstore.o $(OBJ_DIR)/yt/lyrics_manager.o $(OBJ_DIR)/ytmoc/moc_lyrics_worker.o $(OBJ_DIR)/ytmoc/moc_lyrics_manager.o \
	$(OBJ_DIR)/ytmoc/moc_playback.o $(OBJ_DIR)/ytmoc/moc_provider.o $(OBJ_DIR)/ytmoc/moc_http.o \
	$(OBJ_DIR)/ytmoc/moc_downloads.o $(OBJ_DIR)/ytmoc/moc_account.o $(OBJ_DIR)/ytmoc/moc_secretstore.o \

$(TEST_BIN): $(UNIT_OBJECTS) $(OBJ_DIR)/yt/unit_main.o $(VB_LYRICS_LIBRARY) Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(UNIT_OBJECTS) $(OBJ_DIR)/yt/unit_main.o $(VB_LYRICS_LIBRARY) $(LDLIBS)

$(OBJ_DIR)/yt/unit_main.o: tests/unit_main.cpp src/domain.h src/queue.h src/ring.h src/playback.h \
	src/innertube.h src/innertube_player.h src/innertube_client.h src/provider.h src/downloads.h \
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
