# vb::paths: one path resolver shared by native components.
# Standard library and POSIX only; no Qt dependency.
VB_PATHS_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
VB_PATHS_LIBRARY := $(OBJ_DIR)/libvb-paths.a
VB_PATHS_OBJECTS := $(OBJ_DIR)/paths/paths.o

CPPFLAGS += -I$(VB_PATHS_DIR)/include

ifdef VB_SHARED_BUILD
$(VB_PATHS_LIBRARY): $(VB_PATHS_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_PATHS_OBJECTS)

$(OBJ_DIR)/paths/%.o: $(VB_PATHS_DIR)/src/%.cpp $(VB_PATHS_DIR)/include/vb/paths/paths.h $(VB_PATHS_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -MMD -MP -c -o $@ $<

-include $(VB_PATHS_OBJECTS:.o=.d)
else
include $(VB_PATHS_DIR)/../../build/shared.mk
$(eval $(call vb_shared_output,$(VB_PATHS_LIBRARY)))
$(eval $(call vb_shared_output,$(VB_PATHS_OBJECTS)))
endif
