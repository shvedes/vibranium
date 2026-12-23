# Static libvips image helper. Include with BUILD_DIR (and optionally
# OBJ_DIR/LIB_DIR) already set by the component Makefile. Qt6Core remains
# a dynamic system dependency; libvips is a required (fingerprinted)
# dependency of consumers.
VB_IMAGE_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib
VB_IMAGE_LIBRARY := $(OBJ_DIR)/libvb-image.a
VB_IMAGE_OBJECTS := $(addprefix $(OBJ_DIR)/image/,image.o)

VB_IMAGE_PKG_CFLAGS := $(shell $(PKG_CONFIG) --cflags vips 2>/dev/null)
VB_IMAGE_PKG_LIBS := $(shell $(PKG_CONFIG) --libs vips 2>/dev/null)

CPPFLAGS += -I$(VB_IMAGE_DIR)/include
LDLIBS += $(VB_IMAGE_PKG_LIBS)

ifdef VB_SHARED_BUILD
$(VB_IMAGE_LIBRARY): $(VB_IMAGE_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_IMAGE_OBJECTS)

$(OBJ_DIR)/image/image.o: $(VB_IMAGE_DIR)/src/image.cpp $(VB_IMAGE_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(VB_IMAGE_PKG_CFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

-include $(VB_IMAGE_OBJECTS:.o=.d)
else
include $(VB_IMAGE_DIR)/../../build/shared.mk
$(eval $(call vb_shared_output,$(VB_IMAGE_LIBRARY)))
endif
