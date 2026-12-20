# Shared lyrics library unit tests.
#
#   make              build the unit binary into ./build/tests
#   make BUILD_DIR=...  build somewhere else
#   make test           build and run the unit binary
#   make clean          remove this build directory

CXX ?= clang++
CC ?= clang
# `?=` alone is a no-op against GNU make's builtin g++/cc defaults, so
# override only a still-default origin; environment/command-line values win.
ifeq ($(origin CXX),default)
CXX := clang++
endif
ifeq ($(origin CC),default)
CC := clang
endif
AR ?= ar
PKG_CONFIG ?= pkg-config
TEST_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(TEST_DIR)/build
OBJ_DIR ?= $(BUILD_DIR)/obj

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core 2>/dev/null)

ifeq ($(strip $(QT_CFLAGS)),)
$(error Qt6 development files were not found. Install qt6-base and pkgconf)
endif

VB_CXX_STD ?= c++23
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS)

include $(TEST_DIR)/../build.mk

TEST_BIN := $(BUILD_DIR)/tests/lyrics-unit
UNIT_OBJECT := $(OBJ_DIR)/lyrics-tests/unit_main.o
DEPS := $(UNIT_OBJECT:.o=.d)

.PHONY: all clean test
.DEFAULT_GOAL := all

all: $(TEST_BIN)

$(TEST_BIN): $(UNIT_OBJECT) $(VB_LYRICS_LIBRARY) $(TEST_DIR)/Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(UNIT_OBJECT) $(VB_LYRICS_LIBRARY) $(LDLIBS)

$(UNIT_OBJECT): $(TEST_DIR)/unit_main.cpp $(TEST_DIR)/../include/vb/lyrics/lyrics.h $(TEST_DIR)/Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

test: $(TEST_BIN)
	$(TEST_BIN)

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
