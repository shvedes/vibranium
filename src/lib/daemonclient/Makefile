# Standalone build for the daemon client library.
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
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6DBus Qt6Qml 2>/dev/null)

ifeq ($(strip $(QT_CFLAGS)),)
$(error Qt6 development files were not found. Install qt6-base qt6-declarative and pkgconf)
endif

VB_CXX_STD ?= c++23
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP

.DEFAULT_GOAL := all
include build.mk

.PHONY: all clean
all: $(VB_DAEMONCLIENT_LIBRARY)

clean:
	rm -rf $(BUILD_DIR)
