# Layer-shell helper: the typed window-property contract (static archive
# for application code) plus the vb-layer-shell QWaylandShellIntegration
# plugin. Include with BUILD_DIR (and optionally OBJ_DIR) already set by
# the component Makefile. Qt6Core/Qt6Gui/Qt6Qml remain dynamic system
# dependencies; Qt6WaylandClient is needed at plugin link time.
#
# Targets:
#   $(VB_LAYER_SHELL_LIBRARY)  libvb-layershell.a (contract + QML singleton)
#   $(VB_LAYER_SHELL_PLUGIN)   libvb-layer-shell.so for
#                              plugins/wayland-shell-integration/
VB_LAYER_SHELL_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib
VB_LAYER_SHELL_LIBRARY := $(OBJ_DIR)/libvb-layershell.a
VB_LAYER_SHELL_PLUGIN := $(OBJ_DIR)/plugins/wayland-shell-integration/libvb-layer-shell.so
VB_LAYER_SHELL_OBJECTS := $(addprefix $(OBJ_DIR)/layershell/,layershell.o layershellqml.o moc_layershellqml.o)
VB_LAYER_SHELL_PLUGIN_OBJECTS := $(addprefix $(OBJ_DIR)/layer-shell-plugin/,layershellintegration.o layershellsurface.o moc_layershellsurface.o main.o)
VB_LAYER_SHELL_PROTOCOL_DIR := $(OBJ_DIR)/layer-shell-protocol
VB_LAYER_SHELL_PROTOCOL_SOURCES := $(VB_LAYER_SHELL_PROTOCOL_DIR)/wlr-layer-shell-unstable-v1-protocol.o \
	$(VB_LAYER_SHELL_PROTOCOL_DIR)/xdg-shell-protocol.o
WAYLAND_PROTOCOLS_DIR ?= $(shell $(PKG_CONFIG) --variable=pkgdatadir wayland-protocols 2>/dev/null)
WAYLAND_PROTOCOLS_DIR := $(if $(WAYLAND_PROTOCOLS_DIR),$(WAYLAND_PROTOCOLS_DIR),/usr/share/wayland-protocols)
XDG_SHELL_XML := $(WAYLAND_PROTOCOLS_DIR)/stable/xdg-shell/xdg-shell.xml

VB_LAYER_SHELL_MOC := $(firstword $(wildcard /usr/lib/qt6/moc /usr/lib/qt6/libexec/moc /usr/lib/*/qt6/moc) moc)
WAYLAND_SCANNER ?= wayland-scanner

CPPFLAGS += -I$(VB_LAYER_SHELL_DIR)/include -I$(VB_LAYER_SHELL_PROTOCOL_DIR)

# QtWaylandClient private headers live under a versioned directory that
# pkg-config does not advertise. -isystem keeps their own pedantic noise
# out of the warning count.
VB_LAYER_SHELL_QT_VERSION := $(shell $(PKG_CONFIG) --modversion Qt6Core 2>/dev/null)
VB_LAYER_SHELL_QT_INCLUDEDIR := $(shell $(PKG_CONFIG) --variable=includedir Qt6Core 2>/dev/null)
VB_LAYER_SHELL_PRIVATE_CFLAGS := -isystem $(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtCore/$(VB_LAYER_SHELL_QT_VERSION) -isystem $(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtGui/$(VB_LAYER_SHELL_QT_VERSION) -isystem $(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtWaylandClient/$(VB_LAYER_SHELL_QT_VERSION) -isystem $(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtWaylandGlobal/$(VB_LAYER_SHELL_QT_VERSION) -isystem $(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtCore/$(VB_LAYER_SHELL_QT_VERSION)/QtCore -isystem $(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtGui/$(VB_LAYER_SHELL_QT_VERSION)/QtGui -isystem $(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtWaylandClient/$(VB_LAYER_SHELL_QT_VERSION)/QtWaylandClient -isystem $(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtWaylandGlobal/$(VB_LAYER_SHELL_QT_VERSION)/QtWaylandGlobal
VB_LAYER_SHELL_PRIVATE_I := -I$(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtCore/$(VB_LAYER_SHELL_QT_VERSION) -I$(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtGui/$(VB_LAYER_SHELL_QT_VERSION) -I$(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtWaylandClient/$(VB_LAYER_SHELL_QT_VERSION) -I$(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtWaylandGlobal/$(VB_LAYER_SHELL_QT_VERSION) -I$(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtCore/$(VB_LAYER_SHELL_QT_VERSION)/QtCore -I$(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtGui/$(VB_LAYER_SHELL_QT_VERSION)/QtGui -I$(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtWaylandClient/$(VB_LAYER_SHELL_QT_VERSION)/QtWaylandClient -I$(VB_LAYER_SHELL_QT_INCLUDEDIR)/QtWaylandGlobal/$(VB_LAYER_SHELL_QT_VERSION)/QtWaylandGlobal
CPPFLAGS += $(VB_LAYER_SHELL_PRIVATE_CFLAGS)

$(VB_LAYER_SHELL_LIBRARY): $(VB_LAYER_SHELL_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_LAYER_SHELL_OBJECTS)

$(VB_LAYER_SHELL_PLUGIN): $(VB_LAYER_SHELL_PLUGIN_OBJECTS) $(VB_LAYER_SHELL_PROTOCOL_SOURCES) $(VB_LAYER_SHELL_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -shared -o $@ $(VB_LAYER_SHELL_PLUGIN_OBJECTS) $(VB_LAYER_SHELL_PROTOCOL_SOURCES) $(VB_LAYER_SHELL_LIBRARY) $(shell $(PKG_CONFIG) --libs Qt6WaylandClient Qt6Gui Qt6Core wayland-client 2>/dev/null)

$(OBJ_DIR)/layershell/%.o: $(VB_LAYER_SHELL_DIR)/src/%.cpp $(VB_LAYER_SHELL_DIR)/build.mk $(VB_LAYER_SHELL_DIR)/include/vb/layershell/layershell.h
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

$(OBJ_DIR)/layershell/moc_layershellqml.cpp: $(VB_LAYER_SHELL_DIR)/include/vb/layershell/layershell.h $(VB_LAYER_SHELL_DIR)/build.mk
	@mkdir -p $(@D)
	$(VB_LAYER_SHELL_MOC) -I$(VB_LAYER_SHELL_DIR)/include $(shell $(PKG_CONFIG) --cflags Qt6Qml Qt6Gui Qt6Core 2>/dev/null) $< -o $@

$(OBJ_DIR)/layershell/moc_layershellqml.o: $(OBJ_DIR)/layershell/moc_layershellqml.cpp $(VB_LAYER_SHELL_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

$(OBJ_DIR)/layer-shell-plugin/moc_layershellsurface.cpp: $(VB_LAYER_SHELL_DIR)/src/plugin/layershellsurface.h $(VB_LAYER_SHELL_DIR)/build.mk
	@mkdir -p $(@D)
	$(VB_LAYER_SHELL_MOC) -I$(VB_LAYER_SHELL_DIR)/include -I$(VB_LAYER_SHELL_PROTOCOL_DIR) $(VB_LAYER_SHELL_PRIVATE_I) $(shell $(PKG_CONFIG) --cflags Qt6WaylandClient Qt6Gui Qt6Core 2>/dev/null) $< -o $@

$(OBJ_DIR)/layer-shell-plugin/main.moc: $(VB_LAYER_SHELL_DIR)/src/plugin/main.cpp $(VB_LAYER_SHELL_DIR)/src/plugin/vb-layer-shell.json $(VB_LAYER_SHELL_DIR)/build.mk
	@mkdir -p $(@D)
	$(VB_LAYER_SHELL_MOC) -I$(VB_LAYER_SHELL_DIR)/src/plugin -I$(VB_LAYER_SHELL_DIR)/include -I$(VB_LAYER_SHELL_PROTOCOL_DIR) $(VB_LAYER_SHELL_PRIVATE_I) $(shell $(PKG_CONFIG) --cflags Qt6WaylandClient Qt6Gui Qt6Core 2>/dev/null) $< -o $@

$(OBJ_DIR)/layer-shell-plugin/%.o: $(VB_LAYER_SHELL_DIR)/src/plugin/%.cpp $(VB_LAYER_SHELL_DIR)/build.mk $(VB_LAYER_SHELL_PROTOCOL_DIR)/wlr-layer-shell-unstable-v1-client-protocol.h $(VB_LAYER_SHELL_PROTOCOL_DIR)/xdg-shell-client-protocol.h
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) -I$(OBJ_DIR)/layer-shell-plugin $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

$(OBJ_DIR)/layer-shell-plugin/main.o: $(OBJ_DIR)/layer-shell-plugin/main.moc

$(VB_LAYER_SHELL_PROTOCOL_DIR)/wlr-layer-shell-unstable-v1-client-protocol.h: $(VB_LAYER_SHELL_DIR)/protocol/wlr-layer-shell-unstable-v1.xml $(VB_LAYER_SHELL_DIR)/build.mk
	@mkdir -p $(@D)
	$(WAYLAND_SCANNER) client-header $< $@

$(VB_LAYER_SHELL_PROTOCOL_DIR)/wlr-layer-shell-unstable-v1-protocol.c: $(VB_LAYER_SHELL_DIR)/protocol/wlr-layer-shell-unstable-v1.xml $(VB_LAYER_SHELL_DIR)/build.mk
	@mkdir -p $(@D)
	$(WAYLAND_SCANNER) private-code $< $@

$(VB_LAYER_SHELL_PROTOCOL_DIR)/xdg-shell-client-protocol.h: $(XDG_SHELL_XML) $(VB_LAYER_SHELL_DIR)/build.mk
	@mkdir -p $(@D)
	$(WAYLAND_SCANNER) client-header $< $@

$(VB_LAYER_SHELL_PROTOCOL_DIR)/xdg-shell-protocol.c: $(XDG_SHELL_XML) $(VB_LAYER_SHELL_DIR)/build.mk
	@mkdir -p $(@D)
	$(WAYLAND_SCANNER) private-code $< $@

$(VB_LAYER_SHELL_PROTOCOL_DIR)/wlr-layer-shell-unstable-v1-protocol.o: $(VB_LAYER_SHELL_PROTOCOL_DIR)/wlr-layer-shell-unstable-v1-protocol.c $(VB_LAYER_SHELL_DIR)/build.mk
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) -fPIC -MMD -MP -c -o $@ $<

$(VB_LAYER_SHELL_PROTOCOL_DIR)/xdg-shell-protocol.o: $(VB_LAYER_SHELL_PROTOCOL_DIR)/xdg-shell-protocol.c $(VB_LAYER_SHELL_PROTOCOL_DIR)/xdg-shell-client-protocol.h $(VB_LAYER_SHELL_DIR)/build.mk
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) -fPIC -MMD -MP -c -o $@ $<

-include $(VB_LAYER_SHELL_OBJECTS:.o=.d) $(VB_LAYER_SHELL_PLUGIN_OBJECTS:.o=.d) $(VB_LAYER_SHELL_PROTOCOL_SOURCES:.o=.d)
