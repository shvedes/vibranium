# Proof harness build: the layer-shell library, the plugin, and the
# QtQuick proof application. Driven by ./run.sh; nothing here is installed.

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
TEST_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(TEST_DIR)/build
override BUILD_DIR := $(abspath $(BUILD_DIR))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6WaylandClient wayland-client 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Gui Qt6Qml Qt6Quick 2>/dev/null)

ifeq ($(strip $(QT_CFLAGS)),)
$(error Qt6 development files were not found. Install qt6-base, qt6-declarative, qt6-wayland and pkgconf)
endif

VB_CXX_STD ?= c++23
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
CFLAGS ?= -O2 -g -Wall -Wextra -Wpedantic
CPPFLAGS += $(QT_CFLAGS) -fPIC -MMD -MP
LDLIBS += $(QT_LIBS)

include $(TEST_DIR)/../build.mk

RCC := $(firstword $(wildcard /usr/lib/qt6/rcc /usr/lib/qt6/libexec/rcc /usr/lib/*/qt6/rcc) rcc)
PROOF_BIN := $(BUILD_DIR)/tests/vb-layer-shell-proof
PROOF_QRC_CPP := $(OBJ_DIR)/proof/qrc_proof.cpp

.PHONY: all clean
.DEFAULT_GOAL := all
all: $(PROOF_BIN) $(VB_LAYER_SHELL_PLUGIN)

$(PROOF_BIN): $(OBJ_DIR)/proof/main.o $(OBJ_DIR)/proof/qrc_proof.o $(VB_LAYER_SHELL_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJ_DIR)/proof/main.o $(OBJ_DIR)/proof/qrc_proof.o $(VB_LAYER_SHELL_LIBRARY) $(LDLIBS)

$(OBJ_DIR)/proof/main.o: $(TEST_DIR)/proof/main.cpp $(TEST_DIR)/proof/main.qml $(TEST_DIR)/Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(PROOF_QRC_CPP): $(TEST_DIR)/proof/proof.qrc $(TEST_DIR)/proof/main.qml $(TEST_DIR)/Makefile
	@mkdir -p $(@D)
	cd $(TEST_DIR)/proof && $(RCC) --name proof proof.qrc -o $@

$(OBJ_DIR)/proof/qrc_proof.o: $(PROOF_QRC_CPP) $(TEST_DIR)/Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

clean:
	rm -rf $(BUILD_DIR)

-include $(OBJ_DIR)/proof/main.d $(OBJ_DIR)/proof/qrc_proof.d
