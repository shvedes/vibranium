# Vibranium.Host: the QML host types (VbHost singleton, VbProcess,
# VbSocket, VbFileView/JsonAdapter, VbElapsedTimer) plus the
# VbChooser and VbDaemonClient registrations, as a static archive
# for C++ hosts and a QQmlExtensionPlugin .so for module loading.
# Include with BUILD_DIR (and optionally OBJ_DIR) already set by
# the component Makefile. This file also includes the
# portalclient and daemonclient build fragments, because the
# plugin links their archives. A Makefile that needs the plugin
# registers it: $(eval $(call vb_shared_output,$(VB_HOST_PLUGIN))).
VB_HOST_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib
VB_HOST_LIBRARY := $(OBJ_DIR)/libvb-host.a
VB_HOST_PLUGIN_DIR := $(OBJ_DIR)/Vibranium/Host
VB_HOST_PLUGIN := $(VB_HOST_PLUGIN_DIR)/libvb-host-qml.so
VB_HOST_MOC := $(firstword $(wildcard /usr/lib/qt6/moc /usr/lib/qt6/libexec/moc /usr/lib/*/qt6/moc) moc)
VB_HOST_SOURCES := vbhost vbpaths velapsedtimer vprocess vsocket vfileview vbappwindow hostplugin
VB_HOST_OBJECTS := $(addprefix $(OBJ_DIR)/host/,$(addsuffix .o,$(VB_HOST_SOURCES)) moc_vbhost.o moc_vbpaths.o moc_velapsedtimer.o moc_vprocess.o moc_vsocket.o moc_vfileview.o moc_vbappwindow.o moc_hostplugin.o)
VB_HOST_HEADERS := $(addprefix $(VB_HOST_DIR)/include/vb/host/,vbhost.h vbpaths.h velapsedtimer.h vprocess.h vsocket.h vfileview.h vbappwindow.h hostplugin.h)

include $(VB_HOST_DIR)/../paths/build.mk
include $(VB_HOST_DIR)/../portalclient/build.mk
include $(VB_HOST_DIR)/../daemonclient/build.mk
include $(VB_HOST_DIR)/../session/build.mk
VB_HOST_OBJECTS += $(VB_PATHS_OBJECTS)

CPPFLAGS += -I$(VB_HOST_DIR)/include
CPPFLAGS += $(shell $(PKG_CONFIG) --cflags Qt6Concurrent 2>/dev/null)
CPPFLAGS += $(shell $(PKG_CONFIG) --cflags gio-2.0 gio-unix-2.0 libsystemd libpulse 2>/dev/null)
LDLIBS += $(shell $(PKG_CONFIG) --libs gio-2.0 gio-unix-2.0 libsystemd libpulse 2>/dev/null)

$(VB_HOST_PLUGIN_DIR)/qmldir: $(VB_HOST_DIR)/qmlmodule/qmldir
	@mkdir -p $(@D)
	cp $< $@

ifdef VB_SHARED_BUILD
$(VB_HOST_LIBRARY): $(VB_HOST_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_HOST_OBJECTS)

$(VB_HOST_PLUGIN): $(VB_HOST_OBJECTS) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -shared -o $@ $(VB_HOST_OBJECTS) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) $(shell $(PKG_CONFIG) --libs Qt6Qml Qt6Quick Qt6Gui Qt6DBus Qt6Network Qt6Concurrent Qt6Core 2>/dev/null) $(shell $(PKG_CONFIG) --libs gio-2.0 libsystemd libpulse 2>/dev/null) -ldl

$(OBJ_DIR)/host/%.o: $(VB_HOST_DIR)/src/%.cpp $(VB_HOST_DIR)/build.mk $(VB_HOST_HEADERS) $(VB_SESSION_HEADERS)
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

$(OBJ_DIR)/host/moc_%.cpp: $(VB_HOST_DIR)/include/vb/host/%.h $(VB_HOST_DIR)/build.mk
	@mkdir -p $(@D)
	$(VB_HOST_MOC) -I$(VB_HOST_DIR)/include -I$(VB_HOST_DIR)/../portalclient/include -I$(VB_HOST_DIR)/../daemonclient/include $(shell $(PKG_CONFIG) --cflags Qt6Qml Qt6Quick Qt6Gui Qt6DBus Qt6Network Qt6Core 2>/dev/null) $< -o $@

$(OBJ_DIR)/host/moc_%.o: $(OBJ_DIR)/host/moc_%.cpp $(VB_HOST_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

-include $(VB_HOST_OBJECTS:.o=.d)
else
include $(VB_HOST_DIR)/../../build/shared.mk
$(eval $(call vb_shared_output,$(VB_HOST_LIBRARY)))
endif
