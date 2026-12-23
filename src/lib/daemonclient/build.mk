# Daemon1 client: subscribe-before-snapshot protocol, revision-gap
# resync, Transact with expectedRevision, publication-files
# fallback. Also carries the VbDaemonClient QML wrapper type (the
# Vibranium.Host plugin registers it). Include with BUILD_DIR (and
# optionally OBJ_DIR) already set. Qt6Core/Qt6DBus -----------------
# Qt6Qml are dynamic system dependencies.
VB_DAEMONCLIENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib
VB_DAEMONCLIENT_LIBRARY := $(OBJ_DIR)/libvb-daemonclient.a
VB_DAEMONCLIENT_MOC := $(firstword $(wildcard /usr/lib/qt6/moc /usr/lib/qt6/libexec/moc /usr/lib/*/qt6/moc) moc)
VB_DAEMONCLIENT_OBJECTS := $(addprefix $(OBJ_DIR)/daemonclient/,daemonclient.o vbdaemonclient.o moc_daemonclient.o moc_vbdaemonclient.o)
VB_DAEMONCLIENT_HEADERS := $(addprefix $(VB_DAEMONCLIENT_DIR)/include/vb/daemonclient/,daemonclient.h vbdaemonclient.h)

CPPFLAGS += -I$(VB_DAEMONCLIENT_DIR)/include

ifdef VB_SHARED_BUILD
$(VB_DAEMONCLIENT_LIBRARY): $(VB_DAEMONCLIENT_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_DAEMONCLIENT_OBJECTS)

$(OBJ_DIR)/daemonclient/%.o: $(VB_DAEMONCLIENT_DIR)/src/%.cpp $(VB_DAEMONCLIENT_DIR)/build.mk $(VB_DAEMONCLIENT_HEADERS)
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

$(OBJ_DIR)/daemonclient/moc_%.cpp: $(VB_DAEMONCLIENT_DIR)/include/vb/daemonclient/%.h $(VB_DAEMONCLIENT_DIR)/build.mk
	@mkdir -p $(@D)
	$(VB_DAEMONCLIENT_MOC) -I$(VB_DAEMONCLIENT_DIR)/include $(shell $(PKG_CONFIG) --cflags Qt6Qml Qt6DBus Qt6Core 2>/dev/null) $< -o $@

$(OBJ_DIR)/daemonclient/moc_%.o: $(OBJ_DIR)/daemonclient/moc_%.cpp $(VB_DAEMONCLIENT_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

-include $(VB_DAEMONCLIENT_OBJECTS:.o=.d)
else
include $(VB_DAEMONCLIENT_DIR)/../../build/shared.mk
$(eval $(call vb_shared_output,$(VB_DAEMONCLIENT_LIBRARY)))
endif
