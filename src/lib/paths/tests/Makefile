# Unit test for vb::paths.
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
AR ?= ar
CXX ?= clang++
VB_CXX_STD ?= c++23
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
CPPFLAGS += -MMD -MP

include ../build.mk

TEST_BIN := $(BUILD_DIR)/tests/paths-unit
TEST_OBJ := $(BUILD_DIR)/tests/unit_main.o

.PHONY: all clean test
.DEFAULT_GOAL := test

all: $(TEST_BIN)

$(TEST_BIN): $(TEST_OBJ) $(VB_PATHS_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(TEST_OBJ) $(VB_PATHS_LIBRARY) $(LDLIBS)

$(TEST_OBJ): $(COMPONENT_DIR)/unit_main.cpp $(VB_PATHS_DIR)/include/vb/paths/paths.h $(COMPONENT_DIR)/Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

test: $(TEST_BIN)
	$(TEST_BIN)

clean:
	rm -rf $(BUILD_DIR)

-include $(TEST_OBJ:.o=.d) $(VB_PATHS_OBJECTS:.o=.d)
