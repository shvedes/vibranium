# Native file-picker portal component.
#
#   make                         build into ./build/{bin,lib,obj} and stage
#                                the bundle QML under ./build/qml
#   make BUILD_DIR=...          build somewhere else (tests use a temp dir)
#   make $(BUILD_DIR)/tests/vb-file-picker-portal-hooks
#                                build the test-driver variant beside the
#                                release binary (objects under obj/fp-hooks;
#                                the release binary never contains the
#                                test driver; cli/portal-impl asserts its
#                                strings are absent there)
#   make VB_TEST_HOOKS=1        same objects via the default targets
#                                (obj/fp-hooks, bin/vb-file-picker-portal)
#   make metadata|fingerprint   print the update metadata/fingerprint
#   make clean                  remove this build directory
#
# Catalog staging (mirrors the vibranium pattern): make targets
# "all" and "@BUILD@/tests/vb-file-picker-portal-hooks", producing
# bin/vb-file-picker-portal, bin/vb-portal-choose and
# tests/vb-file-picker-portal-hooks under BUILD_DIR.
#
# The bundle staging (COMPONENT_BUNDLE) copies qml/ (PickerHost.qml,
# PickerService.qml, FilePickerWindow.qml, PickerIcons.qml and the
# extracted Picker* controllers/components/helpers) plus the pinned
# Vibranium.Common tree into the generation; stage-qml below is the same layout under
# BUILD_DIR so the in-tree binary runs from its build directory (the
# host's bundle-dir derivation finds ../qml).
#
# This component builds two executables: vb-core-file-picker-portal (the
# org.freedesktop.impl.portal.FileChooser backend, owner of its own
# picker window) and vb-portal-choose (the one-shot script
# client over the portal frontend).

AR ?= ar
WAYLAND_SCANNER ?= wayland-scanner
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
include ../../build/deps.mk
# PATH's moc may be another Qt major version; prefer the Qt6 tools.
MOC ?= $(firstword $(wildcard $(shell qmake6 -query QT_INSTALL_LIBEXECS 2>/dev/null)/moc \
                        $(shell qmake6 -query QT_INSTALL_BINS 2>/dev/null)/moc \
                        /usr/lib/qt6/libexec/moc /usr/lib/qt6/moc) moc)

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
WAYLAND_CLIENT_CFLAGS := $(shell $(PKG_CONFIG) --cflags wayland-client 2>/dev/null)
WAYLAND_CLIENT_LIBS := $(shell $(PKG_CONFIG) --libs wayland-client 2>/dev/null)
WAYLAND_PROTOCOLS_DIR ?= $(shell $(PKG_CONFIG) --variable=pkgdatadir wayland-protocols 2>/dev/null)
WAYLAND_PROTOCOLS_DIR := $(if $(WAYLAND_PROTOCOLS_DIR),$(WAYLAND_PROTOCOLS_DIR),/usr/share/wayland-protocols)
XDG_FOREIGN_XML := $(WAYLAND_PROTOCOLS_DIR)/unstable/xdg-foreign/xdg-foreign-unstable-v2.xml
QT_GUI_INCLUDEDIR := $(shell $(PKG_CONFIG) --variable=includedir Qt6Gui 2>/dev/null)
QT_GUI_VERSION := $(shell $(PKG_CONFIG) --modversion Qt6Gui 2>/dev/null)
QT_CORE_INCLUDEDIR := $(shell $(PKG_CONFIG) --variable=includedir Qt6Core 2>/dev/null)
QT_CORE_VERSION := $(shell $(PKG_CONFIG) --modversion Qt6Core 2>/dev/null)

CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
CFLAGS ?= -O2 -g -Wall -Wextra -Wpedantic
# Hardening that costs no measured runtime, matching the other components.
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) $(WAYLAND_CLIENT_CFLAGS) \
	-I$(QT_GUI_INCLUDEDIR)/QtGui/$(QT_GUI_VERSION) \
	-I$(QT_CORE_INCLUDEDIR)/QtCore/$(QT_CORE_VERSION) \
	-fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS) $(WAYLAND_CLIENT_LIBS)

ifdef VB_TEST_HOOKS
CPPFLAGS += -DVB_TEST_HOOKS=1
endif

COMPONENT_ID := apps/file-picker
COMPONENT_PROTOCOL := 0
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_PROBE_ARGV := --probe
COMPONENT_EXECUTABLES := vb-core-file-picker-portal vb-portal-choose
COMPONENT_LIBRARIES :=
COMPONENT_BUNDLE := file-picker-portal
COMPONENT_BUNDLE_QML := qml
COMPONENT_SOURCE_PATHS := . ../../lib/host ../../lib/paths ../../lib/session ../../lib/portalclient ../../lib/daemonclient ../../lib/cli
PKG_DEPS := Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent wayland-client wayland-protocols
PKG_DEPS_OPTIONAL :=
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

# The host/cli archives are build inputs, not installed libraries.
LIB_DIR := $(BUILD_DIR)/static

include ../../build/component.mk

$(call vb_require_pkg_config,Qt6 development files for the application and the shared host library,Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent,qt6-base qt6-declarative)
$(call vb_require_pkg_config,GIO$(vb_comma) systemd and PulseAudio development files for the shared host library,gio-2.0 gio-unix-2.0 libsystemd libpulse,glib2 systemd-libs libpulse)
$(call vb_require_pkg_config,Wayland client development files,wayland-client,wayland)
$(call vb_require_command,$(WAYLAND_SCANNER),wayland)
$(call vb_require_file,$(XDG_FOREIGN_XML),the xdg-foreign protocol XML,wayland-protocols)

include ../../lib/host/build.mk
include ../../lib/cli/build.mk

TARGET := $(BIN_DIR)/vb-core-file-picker-portal
CHOOSE_TARGET := $(BIN_DIR)/vb-portal-choose
HOOKS_BIN := $(BUILD_DIR)/tests/vb-file-picker-portal-hooks
XDG_FOREIGN_PROTOCOL_DIR := $(OBJ_DIR)/xdg-foreign-protocol
XDG_FOREIGN_PROTOCOL_HEADER := $(XDG_FOREIGN_PROTOCOL_DIR)/xdg-foreign-unstable-v2-client-protocol.h
XDG_FOREIGN_PROTOCOL_SOURCE := $(XDG_FOREIGN_PROTOCOL_DIR)/xdg-foreign-unstable-v2-protocol.c
XDG_FOREIGN_PROTOCOL_OBJECT := $(XDG_FOREIGN_PROTOCOL_DIR)/xdg-foreign-unstable-v2-protocol.o
BASE_SOURCES := src/main.cpp src/portalservice.cpp src/portaloptions.cpp src/pickersession.cpp src/pickerparent.cpp
SOURCES := $(BASE_SOURCES)
ifdef VB_TEST_HOOKS
SOURCES += src/testdriver.cpp
endif
HOOK_SOURCES := $(BASE_SOURCES)
HOOK_SOURCES += src/testdriver.cpp

# Per-variant object directories: flipping VB_TEST_HOOKS selects a
# different directory, so stale objects from another variant are never
# reused. The hooks target always uses the fp-hooks directory,
# mirroring the vibranium-hooks build.
FP_VARIANT := fp
ifdef VB_TEST_HOOKS
FP_VARIANT := fp-hooks
endif
HOOK_VARIANT := fp-hooks

OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/$(FP_VARIANT)/%.o,$(SOURCES))
MOC_BASENAMES := moc_portalservice.o moc_pickersession.o
MOC_OBJECTS := $(addprefix $(OBJ_DIR)/$(FP_VARIANT)/,$(MOC_BASENAMES))
ifdef VB_TEST_HOOKS
MOC_OBJECTS += $(OBJ_DIR)/$(FP_VARIANT)/moc_testdriver.o
endif
CHOOSE_OBJECTS := $(OBJ_DIR)/$(FP_VARIANT)/choose_main.o
HOOK_MOC_OBJECTS := $(addprefix $(OBJ_DIR)/$(HOOK_VARIANT)/,$(MOC_BASENAMES) moc_testdriver.o)
ifeq ($(FP_VARIANT),$(HOOK_VARIANT))
HOOK_OBJECTS := $(OBJECTS)
HOOK_MOC_OBJECTS := $(MOC_OBJECTS)
else
HOOK_OBJECTS := $(patsubst src/%.cpp,$(OBJ_DIR)/$(HOOK_VARIANT)/%.o,$(HOOK_SOURCES))
endif
DEPS := $(OBJECTS:.o=.d) $(MOC_OBJECTS:.o=.d) $(CHOOSE_OBJECTS:.o=.d) $(XDG_FOREIGN_PROTOCOL_OBJECT:.o=.d)
ifneq ($(FP_VARIANT),$(HOOK_VARIANT))
DEPS += $(HOOK_OBJECTS:.o=.d) $(HOOK_MOC_OBJECTS:.o=.d)
endif

STAGE_QML := $(BUILD_DIR)/qml
COMMON_QML := $(NATIVE_ROOT)/../src/ui-kit/Vibranium/Common

.PHONY: all clean stage-qml hooks
.DEFAULT_GOAL := all

all: $(TARGET) $(CHOOSE_TARGET) stage-qml

hooks: $(HOOKS_BIN)

$(TARGET): $(OBJECTS) $(MOC_OBJECTS) $(XDG_FOREIGN_PROTOCOL_OBJECT) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(MOC_OBJECTS) $(XDG_FOREIGN_PROTOCOL_OBJECT) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) $(LDLIBS) -ldl

$(CHOOSE_TARGET): $(CHOOSE_OBJECTS) $(VB_PORTALCLIENT_LIBRARY) $(VB_CLI_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(CHOOSE_OBJECTS) $(VB_PORTALCLIENT_LIBRARY) $(VB_CLI_LIBRARY) $(LDLIBS) -ldl

$(HOOKS_BIN): $(HOOK_OBJECTS) $(HOOK_MOC_OBJECTS) $(XDG_FOREIGN_PROTOCOL_OBJECT) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(HOOK_OBJECTS) $(HOOK_MOC_OBJECTS) $(XDG_FOREIGN_PROTOCOL_OBJECT) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) $(LDLIBS) -ldl

$(OBJ_DIR)/$(FP_VARIANT)/%.o: src/%.cpp $(XDG_FOREIGN_PROTOCOL_HEADER) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) -I$(XDG_FOREIGN_PROTOCOL_DIR) $(CXXFLAGS) -c -o $@ $<

$(OBJ_DIR)/$(FP_VARIANT)/moc_%.cpp: src/%.h Makefile
	@mkdir -p $(@D)
	$(MOC) $(QT_CFLAGS) -I$(COMPONENT_DIR)/src -I$(COMPONENT_DIR)/../../lib/host/include -I$(COMPONENT_DIR)/../../lib/portalclient/include -I$(COMPONENT_DIR)/../../lib/cli/include -o $@ $<

$(OBJ_DIR)/$(FP_VARIANT)/moc_%.o: $(OBJ_DIR)/$(FP_VARIANT)/moc_%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(XDG_FOREIGN_PROTOCOL_HEADER): $(XDG_FOREIGN_XML) Makefile
	@mkdir -p $(@D)
	$(WAYLAND_SCANNER) client-header $< $@

$(XDG_FOREIGN_PROTOCOL_SOURCE): $(XDG_FOREIGN_XML) Makefile
	@mkdir -p $(@D)
	$(WAYLAND_SCANNER) private-code $< $@

$(XDG_FOREIGN_PROTOCOL_OBJECT): $(XDG_FOREIGN_PROTOCOL_SOURCE) $(XDG_FOREIGN_PROTOCOL_HEADER) Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) -I$(XDG_FOREIGN_PROTOCOL_DIR) $(CFLAGS) -fPIC -MMD -MP -c -o $@ $<

ifneq ($(FP_VARIANT),$(HOOK_VARIANT))
$(OBJ_DIR)/$(HOOK_VARIANT)/%.o: src/%.cpp $(XDG_FOREIGN_PROTOCOL_HEADER) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) -I$(XDG_FOREIGN_PROTOCOL_DIR) -DVB_TEST_HOOKS=1 $(CXXFLAGS) -c -o $@ $<

$(OBJ_DIR)/$(HOOK_VARIANT)/moc_%.cpp: src/%.h Makefile
	@mkdir -p $(@D)
	$(MOC) $(QT_CFLAGS) -I$(COMPONENT_DIR)/src -I$(COMPONENT_DIR)/../../lib/host/include -I$(COMPONENT_DIR)/../../lib/portalclient/include -I$(COMPONENT_DIR)/../../lib/cli/include -o $@ $<

$(OBJ_DIR)/$(HOOK_VARIANT)/moc_%.o: $(OBJ_DIR)/$(HOOK_VARIANT)/moc_%.cpp Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) -DVB_TEST_HOOKS=1 $(CXXFLAGS) -c -o $@ $<
endif

# Dev-tree mirror of the bundle layout vb-native stages: the picker
# QML at the bundle root plus the pinned Common copy, so the binary
# finds its imports through the host's <exe-dir>/../qml derivation.
# The Host plugin deliberately does not stage here: the binary
# registers Vibranium.Host statically (vb::host::run), and a staged
# plugin double-registers the namespace at import. The rm below keeps
# removing any stale staged copy from older build trees.
stage-qml:
	@mkdir -p $(STAGE_QML)/Vibranium
	rm -rf $(STAGE_QML)/PickerHost.qml $(STAGE_QML)/PickerService.qml \
		$(STAGE_QML)/FilePickerWindow.qml $(STAGE_QML)/PickerIcons.qml \
		$(STAGE_QML)/PickerPlacesController.qml $(STAGE_QML)/PickerPlacesLogic.js \
		$(STAGE_QML)/PickerSidebar.qml $(STAGE_QML)/PickerPathController.qml \
		$(STAGE_QML)/PickerPathLogic.js $(STAGE_QML)/PickerPathPopup.qml \
		$(STAGE_QML)/PickerListingController.qml $(STAGE_QML)/PickerListingLogic.js \
		$(STAGE_QML)/PickerSelectionController.qml $(STAGE_QML)/PickerSelectionLogic.js \
		$(STAGE_QML)/PickerDialogs.qml $(STAGE_QML)/PickerDialogsController.qml \
		$(STAGE_QML)/PickerContextMenus.qml $(STAGE_QML)/PickerMenusController.qml \
		$(STAGE_QML)/PickerHeader.qml $(STAGE_QML)/PickerListingView.qml \
		$(STAGE_QML)/PickerPreviewPane.qml $(STAGE_QML)/PickerFooter.qml \
		$(STAGE_QML)/Vibranium/Common $(STAGE_QML)/Vibranium/Host
	cp -a $(COMPONENT_DIR)/qml/PickerHost.qml $(COMPONENT_DIR)/qml/PickerService.qml \
		$(COMPONENT_DIR)/qml/FilePickerWindow.qml $(COMPONENT_DIR)/qml/PickerIcons.qml \
		$(COMPONENT_DIR)/qml/PickerPlacesController.qml \
		$(COMPONENT_DIR)/qml/PickerPlacesLogic.js \
		$(COMPONENT_DIR)/qml/PickerSidebar.qml \
		$(COMPONENT_DIR)/qml/PickerPathController.qml \
		$(COMPONENT_DIR)/qml/PickerPathLogic.js \
		$(COMPONENT_DIR)/qml/PickerPathPopup.qml \
		$(COMPONENT_DIR)/qml/PickerListingController.qml \
		$(COMPONENT_DIR)/qml/PickerListingLogic.js \
		$(COMPONENT_DIR)/qml/PickerSelectionController.qml \
		$(COMPONENT_DIR)/qml/PickerSelectionLogic.js \
		$(COMPONENT_DIR)/qml/PickerDialogs.qml \
		$(COMPONENT_DIR)/qml/PickerDialogsController.qml \
		$(COMPONENT_DIR)/qml/PickerContextMenus.qml \
		$(COMPONENT_DIR)/qml/PickerMenusController.qml \
		$(COMPONENT_DIR)/qml/PickerHeader.qml \
		$(COMPONENT_DIR)/qml/PickerListingView.qml \
		$(COMPONENT_DIR)/qml/PickerPreviewPane.qml \
		$(COMPONENT_DIR)/qml/PickerFooter.qml \
		$(STAGE_QML)/
	cp -a $(COMMON_QML) $(STAGE_QML)/Vibranium/Common

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
