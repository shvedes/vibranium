# Shared runtime path resolver (vb::paths).
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
AR ?= ar
CXX ?= clang++
VB_CXX_STD ?= c++23
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
CPPFLAGS += -MMD -MP

include build.mk

.PHONY: all clean test
.DEFAULT_GOAL := all

all: $(VB_PATHS_LIBRARY)

test: all
	$(MAKE) -C tests test

clean:
	rm -rf $(BUILD_DIR)

-include $(VB_PATHS_OBJECTS:.o=.d)
