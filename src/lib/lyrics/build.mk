# Static shared-lyrics helper (LRC parse/write, lrclib scoring). Include
# with BUILD_DIR (and optionally OBJ_DIR) set by the component Makefile.
# Pure Qt6Core; no external dependency.
VB_LYRICS_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
VB_LYRICS_LIBRARY := $(OBJ_DIR)/libvb-lyrics.a
VB_LYRICS_OBJECTS := $(addprefix $(OBJ_DIR)/lyrics/,lyrics.o)

CPPFLAGS += -I$(VB_LYRICS_DIR)/include

ifdef VB_SHARED_BUILD
$(VB_LYRICS_LIBRARY): $(VB_LYRICS_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_LYRICS_OBJECTS)

$(OBJ_DIR)/lyrics/lyrics.o: $(VB_LYRICS_DIR)/src/lyrics.cpp $(VB_LYRICS_DIR)/include/vb/lyrics/lyrics.h $(VB_LYRICS_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

-include $(VB_LYRICS_OBJECTS:.o=.d)
else
include $(VB_LYRICS_DIR)/../../build/shared.mk
$(eval $(call vb_shared_output,$(VB_LYRICS_LIBRARY)))
endif
