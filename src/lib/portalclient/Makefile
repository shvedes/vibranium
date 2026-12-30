# Standalone build for the portal client library.
#
#   make              build the static archive into ./build/obj
#   make BUILD_DIR=...  build somewhere else
#   make clean        remove this build directory

CXX ?= clang++
CC ?= clang
ifeq ($(origin CXX),default)
CXX := clang++
endif
ifeq ($(origin CC),default)
CC := clang
endif
AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
override BUILD_DIR := $(abspath $(BUILD_DIR))
include ../../build/deps.mk
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6DBus 2>/dev/null)

$(call vb_require_pkg_config,Qt6 development files,Qt6Core Qt6Gui Qt6DBus,qt6-base)

VB_CXX_STD ?= c++23
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP

.DEFAULT_GOAL := all
include build.mk

.PHONY: all clean
all: $(VB_PORTALCLIENT_LIBRARY)

clean:
	rm -rf $(BUILD_DIR)
