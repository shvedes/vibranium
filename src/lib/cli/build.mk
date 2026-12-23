# Static CLI helper. Include with BUILD_DIR (and optionally OBJ_DIR)
# already set by the component Makefile. The library has no dependencies
# beyond the C++ standard library; there is nothing to link system-wide.
# The archive lives under OBJ_DIR, never the staged LIB_DIR: several
# components link it, and the generation staging rejects payload
# collisions between components.
VB_CLI_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib
VB_CLI_LIBRARY := $(OBJ_DIR)/libvb-cli.a
VB_CLI_OBJECTS := $(addprefix $(OBJ_DIR)/cli/,cli.o shellclient.o)

CPPFLAGS += -I$(VB_CLI_DIR)/include

ifdef VB_SHARED_BUILD
$(VB_CLI_LIBRARY): $(VB_CLI_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_CLI_OBJECTS)

$(OBJ_DIR)/cli/%.o: $(VB_CLI_DIR)/src/%.cpp $(VB_CLI_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

-include $(VB_CLI_OBJECTS:.o=.d)
else
include $(VB_CLI_DIR)/../../build/shared.mk
$(eval $(call vb_shared_output,$(VB_CLI_LIBRARY)))
endif
