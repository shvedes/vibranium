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
BUILD_DIR ?= build
override BUILD_DIR := $(abspath $(BUILD_DIR))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core)
CPPFLAGS += $(QT_CFLAGS)
VB_CXX_STD ?= c++23
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic

.DEFAULT_GOAL := all
include build.mk

.PHONY: all clean
all: $(VB_NATIVE_IPC_LIBRARY)

clean:
	rm -rf $(BUILD_DIR)
