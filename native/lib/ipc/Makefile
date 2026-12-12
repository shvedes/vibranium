CXX ?= g++
AR ?= ar
PKG_CONFIG ?= pkg-config
BUILD_DIR ?= build
override BUILD_DIR := $(abspath $(BUILD_DIR))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core)
CPPFLAGS += $(QT_CFLAGS)
CXXFLAGS ?= -O2 -g -std=c++20 -Wall -Wextra -Wpedantic

.DEFAULT_GOAL := all
include build.mk

.PHONY: all clean
all: $(VB_NATIVE_IPC_LIBRARY)

clean:
	rm -rf $(BUILD_DIR)
