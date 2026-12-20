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
BUILD_DIR ?= build
override BUILD_DIR := $(abspath $(BUILD_DIR))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib

VB_CXX_STD ?= c++23
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic

.DEFAULT_GOAL := all
include build.mk

.PHONY: all clean test
all: $(VB_CLI_LIBRARY)

test:
	./tests/run.sh

clean:
	rm -rf $(BUILD_DIR)
