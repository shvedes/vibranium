# Session helper: single instance, org.freedesktop.Application and
# org.vibranium.AppControl1 adaptors, activation-token passthrough,
# systemd scope helpers. Include with BUILD_DIR (and optionally
# OBJ_DIR) already set by the component Makefile. Qt6Core/Qt6Gui/
# Qt6DBus remain dynamic system dependencies; the archive lives
# under OBJ_DIR, never the staged LIB_DIR (see src/lib/ipc/build.mk).
ifndef VB_SESSION_DIR
VB_SESSION_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib
VB_SESSION_LIBRARY := $(OBJ_DIR)/libvb-session.a
VB_SESSION_MOC := $(firstword $(wildcard /usr/lib/qt6/moc /usr/lib/qt6/libexec/moc /usr/lib/*/qt6/moc) moc)
VB_SESSION_OBJECTS := $(addprefix $(OBJ_DIR)/session/,scope.o applicationadaptor.o appcontrol.o singleinstance.o sessionservice.o launchintent.o presentation.o moc_applicationadaptor.o moc_appcontrol.o moc_singleinstance.o moc_sessionservice.o moc_presentation.o)
VB_SESSION_HEADERS := $(addprefix $(VB_SESSION_DIR)/include/vb/session/,scope.h applicationadaptor.h appcontrol.h singleinstance.h sessionservice.h launchintent.h presentation.h)

CPPFLAGS += -I$(VB_SESSION_DIR)/include

ifdef VB_SHARED_BUILD
$(VB_SESSION_LIBRARY): $(VB_SESSION_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_SESSION_OBJECTS)

$(OBJ_DIR)/session/%.o: $(VB_SESSION_DIR)/src/%.cpp $(VB_SESSION_DIR)/build.mk $(VB_SESSION_HEADERS)
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

$(OBJ_DIR)/session/moc_%.cpp: $(VB_SESSION_DIR)/include/vb/session/%.h $(VB_SESSION_DIR)/build.mk
	@mkdir -p $(@D)
	$(VB_SESSION_MOC) -I$(VB_SESSION_DIR)/include $(shell $(PKG_CONFIG) --cflags Qt6DBus Qt6Gui Qt6Core 2>/dev/null) $< -o $@

$(OBJ_DIR)/session/moc_%.o: $(OBJ_DIR)/session/moc_%.cpp $(VB_SESSION_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

-include $(VB_SESSION_OBJECTS:.o=.d)
else
include $(VB_SESSION_DIR)/../../build/shared.mk
$(eval $(call vb_shared_output,$(VB_SESSION_LIBRARY)))
endif
endif
