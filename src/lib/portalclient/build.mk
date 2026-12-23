# FileChooser portal client (async) plus the VbChooser QML wrapper
# type (registered by the Vibranium.Host plugin). Include with
# BUILD_DIR (and optionally OBJ_DIR) already set. Qt6Core/Qt6Gui/
# Qt6DBus are dynamic system dependencies.
VB_PORTALCLIENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib
VB_PORTALCLIENT_LIBRARY := $(OBJ_DIR)/libvb-portalclient.a
VB_PORTALCLIENT_MOC := $(firstword $(wildcard /usr/lib/qt6/moc /usr/lib/qt6/libexec/moc /usr/lib/*/qt6/moc) moc)
VB_PORTALCLIENT_OBJECTS := $(addprefix $(OBJ_DIR)/portalclient/,portalclient.o vbchooser.o moc_portalclient.o moc_vbchooser.o)
VB_PORTALCLIENT_HEADERS := $(addprefix $(VB_PORTALCLIENT_DIR)/include/vb/portalclient/,portalclient.h vbchooser.h)

CPPFLAGS += -I$(VB_PORTALCLIENT_DIR)/include

ifdef VB_SHARED_BUILD
$(VB_PORTALCLIENT_LIBRARY): $(VB_PORTALCLIENT_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_PORTALCLIENT_OBJECTS)

$(OBJ_DIR)/portalclient/%.o: $(VB_PORTALCLIENT_DIR)/src/%.cpp $(VB_PORTALCLIENT_DIR)/build.mk $(VB_PORTALCLIENT_HEADERS)
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

$(OBJ_DIR)/portalclient/moc_%.cpp: $(VB_PORTALCLIENT_DIR)/include/vb/portalclient/%.h $(VB_PORTALCLIENT_DIR)/build.mk
	@mkdir -p $(@D)
	$(VB_PORTALCLIENT_MOC) -I$(VB_PORTALCLIENT_DIR)/include $(shell $(PKG_CONFIG) --cflags Qt6Gui Qt6DBus Qt6Core 2>/dev/null) $< -o $@

$(OBJ_DIR)/portalclient/moc_%.o: $(OBJ_DIR)/portalclient/moc_%.cpp $(VB_PORTALCLIENT_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

-include $(VB_PORTALCLIENT_OBJECTS:.o=.d)
else
include $(VB_PORTALCLIENT_DIR)/../../build/shared.mk
$(eval $(call vb_shared_output,$(VB_PORTALCLIENT_LIBRARY)))
endif
