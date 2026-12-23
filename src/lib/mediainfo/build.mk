# Static MediaInfo helper. Include with BUILD_DIR (and optionally OBJ_DIR)
# already set by the component Makefile. Qt6Core remains a dynamic system
# dependency of the executable; libmediainfo stays dynamic and optional:
# without its development package the archive compiles the stub and
# vb::mediainfo::available() reports false. The archive lives under OBJ_DIR,
# never the staged LIB_DIR (see src/lib/ipc/build.mk).
VB_MEDIAINFO_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
VB_MEDIAINFO_LIBRARY := $(OBJ_DIR)/libvb-mediainfo.a
VB_MEDIAINFO_OBJECTS := $(addprefix $(OBJ_DIR)/mediainfo/,mediainfo.o card.o)
VB_MEDIAINFO_QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core 2>/dev/null)

VB_MEDIAINFO_PKG_CFLAGS := $(shell $(PKG_CONFIG) --cflags libmediainfo 2>/dev/null)
VB_MEDIAINFO_PKG_LIBS := $(shell $(PKG_CONFIG) --libs libmediainfo 2>/dev/null)
VB_MEDIAINFO_FOUND := $(shell $(PKG_CONFIG) --exists libmediainfo 2>/dev/null && echo yes)

CPPFLAGS += -I$(VB_MEDIAINFO_DIR)/include
ifeq ($(VB_MEDIAINFO_FOUND),yes)
VB_MEDIAINFO_CPPFLAGS := $(VB_MEDIAINFO_PKG_CFLAGS) -DHAVE_MEDIAINFO=1
LDLIBS += $(VB_MEDIAINFO_PKG_LIBS)
VB_FINGERPRINT_CPPFLAGS += -DHAVE_MEDIAINFO=$(VB_MEDIAINFO_FOUND)
else
VB_MEDIAINFO_CPPFLAGS :=
VB_FINGERPRINT_CPPFLAGS += -DHAVE_MEDIAINFO=
endif

ifdef VB_SHARED_BUILD
$(VB_MEDIAINFO_LIBRARY): $(VB_MEDIAINFO_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_MEDIAINFO_OBJECTS)

$(OBJ_DIR)/mediainfo/mediainfo.o: $(VB_MEDIAINFO_DIR)/src/mediainfo.cpp $(VB_MEDIAINFO_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(VB_MEDIAINFO_QT_CFLAGS) $(VB_MEDIAINFO_CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

$(OBJ_DIR)/mediainfo/card.o: $(VB_MEDIAINFO_DIR)/src/card.cpp $(VB_MEDIAINFO_DIR)/include/vb/mediainfo/card.h $(VB_MEDIAINFO_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(VB_MEDIAINFO_CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

-include $(VB_MEDIAINFO_OBJECTS:.o=.d)
else
include $(VB_MEDIAINFO_DIR)/../../build/shared.mk
$(eval $(call vb_shared_output,$(VB_MEDIAINFO_LIBRARY)))
endif
