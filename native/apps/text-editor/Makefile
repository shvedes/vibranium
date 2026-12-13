# Native text-editor component.
#
#   make                         build into ./build/{bin,lib,obj}
#   make BUILD_DIR=...           build somewhere else (tests use a temp dir)
#   make metadata|fingerprint    print the update metadata/fingerprint
#   make clean                   remove this build directory

CXX ?= g++
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core 2>/dev/null)

ifeq ($(strip $(QT_CFLAGS)),)
$(error Qt6Core development files were not found. Install qt6-base and pkgconf)
endif

CXXFLAGS ?= -O2 -g -std=c++20 -Wall -Wextra -Wpedantic
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP
LDLIBS += $(QT_LIBS)

COMPONENT_ID := apps/text-editor
COMPONENT_PROTOCOL := 2
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_EXECUTABLES := vb-text-editor
COMPONENT_LIBRARIES :=
COMPONENT_SOURCE_PATHS := . ../../lib/ipc
PKG_DEPS := Qt6Core
PKG_DEPS_OPTIONAL :=
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

# The IPC archive is a build input, not an installed library. It lives outside
# build/lib so two components that link it cannot stage the same payload; the
# staging step copies every file under lib/ into the generation.
LIB_DIR := $(BUILD_DIR)/ipc

include ../../build/component.mk
include ../../lib/ipc/build.mk

TARGET := $(BIN_DIR)/vb-text-editor
SOURCES := src/main.cpp src/document.cpp src/linediff.cpp src/history.cpp src/vim.cpp src/service.cpp src/controlservice.cpp
UNIT_SOURCES := src/document.cpp src/linediff.cpp src/history.cpp src/vim.cpp
OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/te/%.o,$(SOURCES))
DEPS := $(OBJECTS:.o=.d)

.PHONY: all clean test bench grapheme
.DEFAULT_GOAL := all

all: $(TARGET)

$(TARGET): $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(VB_NATIVE_IPC_LIBRARY) $(LDLIBS)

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

$(BENCH_BIN): tests/bench.cpp src/document.cpp src/history.cpp src/vim.cpp src/document.h src/vim.h src/history.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -Isrc -o $@ tests/bench.cpp src/document.cpp src/history.cpp src/vim.cpp $(LDLIBS)

$(GRAPHEME_BIN): tests/grapheme_main.cpp $(UNIT_SOURCES) src/document.h src/history.h src/vim.h src/linediff.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -o $@ tests/grapheme_main.cpp $(UNIT_SOURCES) $(LDLIBS)

test: $(TEST_BIN)
	$(TEST_BIN)

bench: $(BENCH_BIN)
	$(BENCH_BIN)

# Isolated grapheme verification under explicit memory/time caps. Each case
# is printed to stderr before it runs, so an abort names the exact input.
grapheme: $(GRAPHEME_BIN)
	@bash -c 'ulimit -v 2097152; exec timeout 60 $(GRAPHEME_BIN)'

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
