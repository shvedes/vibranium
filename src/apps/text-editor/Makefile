# Native text-editor component.
#
#   make                         build into ./build/{bin,lib,obj}
#   make BUILD_DIR=...           build somewhere else (tests use a temp dir)
#   make metadata|fingerprint    print the update metadata/fingerprint
#   make clean                   remove this build directory

CXX ?= clang++
CC ?= clang
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
include ../../build/deps.mk

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)

CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP
LDLIBS += $(QT_LIBS)

COMPONENT_ID := apps/text-editor
COMPONENT_PROTOCOL := 2
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_PROBE_ARGV := --probe
COMPONENT_EXECUTABLES := vb-app-text-editor
COMPONENT_LIBRARIES :=
COMPONENT_BUNDLE := text-editor
COMPONENT_BUNDLE_QML := qml
COMPONENT_SOURCE_PATHS := . ../../lib/ipc ../../lib/host ../../lib/paths ../../lib/session ../../lib/portalclient ../../lib/daemonclient
PKG_DEPS := Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent
PKG_DEPS_OPTIONAL :=
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

# The IPC archive is a build input, not an installed library. It lives outside
# build/lib so two components that link it cannot stage the same payload; the
# staging step copies every file under lib/ into the generation.
LIB_DIR := $(BUILD_DIR)/ipc

include ../../build/component.mk

$(call vb_require_pkg_config,Qt6 development files for the application and the shared host library,Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent,qt6-base qt6-declarative)
$(call vb_require_pkg_config,GIO$(vb_comma) systemd and PulseAudio development files for the shared host library,gio-2.0 gio-unix-2.0 libsystemd libpulse,glib2 systemd-libs libpulse)

include ../../lib/ipc/build.mk
include ../../lib/host/build.mk
include ../../lib/session/build.mk

TARGET := $(BIN_DIR)/vb-app-text-editor
SOURCES := src/document.cpp src/linediff.cpp src/history.cpp src/vim.cpp src/vimcommands.cpp src/vimkeys.cpp src/service.cpp src/fileio.cpp src/backendtypes.cpp
UNIT_SOURCES := src/document.cpp src/linediff.cpp src/history.cpp src/vim.cpp src/vimcommands.cpp src/vimkeys.cpp src/fileio.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/te/%.o,$(SOURCES))
DEPS := $(OBJECTS:.o=.d)

MOC ?= $(firstword $(wildcard $(shell qmake6 -query QT_INSTALL_LIBEXECS 2>/dev/null)/moc \
                        $(shell qmake6 -query QT_INSTALL_BINS 2>/dev/null)/moc \
                        /usr/lib/qt6/libexec/moc /usr/lib/qt6/moc) moc)

# GUI application: links the static host/session archives plus
# the portal and daemon clients, the same set the other apps link.
APP_SOURCES := app/main.cpp app/texteditorbridge.cpp app/texteditorbackendbridge.cpp app/texteditorbackendapi.cpp
APP_OBJECTS := $(patsubst app/%.cpp,$(OBJ_DIR)/teapp/%.o,$(APP_SOURCES))
BRIDGE_MOC := $(OBJ_DIR)/teapp/moc_texteditorbridge.cpp
BRIDGE_MOC_OBJ := $(OBJ_DIR)/teapp/moc_texteditorbridge.o
BACKEND_MOC := $(OBJ_DIR)/teapp/moc_texteditorbackendbridge.cpp
BACKEND_MOC_OBJ := $(OBJ_DIR)/teapp/moc_texteditorbackendbridge.o
APP_DEPS := $(APP_OBJECTS:.o=.d) $(BRIDGE_MOC_OBJ:.o=.d) $(BACKEND_MOC_OBJ:.o=.d)

STAGE_QML := $(BUILD_DIR)/qml
COMMON_QML := $(NATIVE_ROOT)/../src/ui-kit/Vibranium/Common

.PHONY: all clean test bench grapheme stage-qml
.DEFAULT_GOAL := all

all: $(TARGET) stage-qml

$(TARGET): $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(BRIDGE_MOC_OBJ) $(BACKEND_MOC_OBJ) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) $(APP_OBJECTS)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(APP_OBJECTS) $(BRIDGE_MOC_OBJ) $(BACKEND_MOC_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) -ldl $(LDLIBS)

$(OBJ_DIR)/teapp/%.o: app/%.cpp app/texteditorbridge.h app/texteditorbackendbridge.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(BRIDGE_MOC): app/texteditorbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $< -o $@

$(BRIDGE_MOC_OBJ): $(BRIDGE_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(BACKEND_MOC): app/texteditorbackendbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp $(QT_CFLAGS) $< -o $@

$(BACKEND_MOC_OBJ): $(BACKEND_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

# Dev-tree mirror of the bundle layout vb-native stages.
stage-qml:
	@mkdir -p $(STAGE_QML)/Vibranium
	rm -rf $(STAGE_QML)/TextEditor $(STAGE_QML)/Vibranium/Common
	cp -a $(COMPONENT_DIR)/qml/TextEditor $(STAGE_QML)/TextEditor
	cp -a $(COMMON_QML) $(STAGE_QML)/Vibranium/Common

$(OBJ_DIR)/te/%.o: src/%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

TEST_BIN := $(BUILD_DIR)/tests/te-unit
BENCH_BIN := $(BUILD_DIR)/tests/te-bench
GRAPHEME_BIN := $(BUILD_DIR)/tests/te-grapheme

# The unit binary links the same translation-unit objects the service
# binary is built from, so one make invocation that builds both (the
# test artifact preparation does) compiles each shared source once.
UNIT_OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/te/%.o,$(UNIT_SOURCES))

$(TEST_BIN): $(UNIT_OBJECTS) $(OBJ_DIR)/te/unit_main.o src/document.h src/history.h src/vim.h src/linediff.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(UNIT_OBJECTS) $(OBJ_DIR)/te/unit_main.o $(LDLIBS)

$(OBJ_DIR)/te/unit_main.o: tests/unit_main.cpp src/document.h src/history.h src/vim.h src/linediff.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(BENCH_BIN): tests/bench.cpp src/document.cpp src/history.cpp src/vim.cpp src/vimcommands.cpp src/vimkeys.cpp src/document.h src/vim.h src/vimutil.h src/history.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -o $@ tests/bench.cpp src/document.cpp src/history.cpp src/vim.cpp src/vimcommands.cpp src/vimkeys.cpp $(LDLIBS)

$(GRAPHEME_BIN): tests/grapheme_main.cpp $(UNIT_SOURCES) src/document.h src/history.h src/vim.h src/linediff.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -o $@ tests/grapheme_main.cpp $(UNIT_SOURCES) $(LDLIBS)

test: $(TEST_BIN)
	$(TEST_BIN)

# Test-only stdio backend harness: speaks the original JSON-lines protocol
# so the stdio suites keep working without shipping transport code in the app.
HARNESS_BIN := $(BUILD_DIR)/tests/te-backend-harness
HARNESS_OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/te/%.o,$(SOURCES))
HARNESS_OBJ := $(OBJ_DIR)/te/backend_harness.o

$(HARNESS_OBJ): tests/backend_harness.cpp src/service.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -c -o $@ $<

$(HARNESS_BIN): $(HARNESS_OBJECTS) $(HARNESS_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_PATHS_OBJECTS) Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(HARNESS_OBJECTS) $(HARNESS_OBJ) $(VB_NATIVE_IPC_LIBRARY) $(VB_PATHS_OBJECTS) $(LDLIBS)

.PHONY: backend-harness
backend-harness: $(HARNESS_BIN)

bench: $(BENCH_BIN)
	$(BENCH_BIN)

# Isolated grapheme verification under explicit memory/time caps. Each case
# is printed to stderr before it runs, so an abort names the exact input.
grapheme: $(GRAPHEME_BIN)
	@bash -c 'ulimit -v 2097152; exec timeout 60 $(GRAPHEME_BIN)'

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
-include $(APP_DEPS)
