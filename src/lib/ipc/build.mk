# Static IPC helper. Include with BUILD_DIR (and optionally OBJ_DIR)
# already set by the component Makefile. Qt6Core remains a dynamic system
# dependency of the executable; the IPC code itself is linked into it.
# The archive lives under OBJ_DIR, never the staged LIB_DIR: several
# components link it, and the generation staging rejects payload
# collisions between components.
VB_NATIVE_IPC_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib
VB_NATIVE_IPC_LIBRARY := $(OBJ_DIR)/libvb-native-ipc.a
VB_NATIVE_IPC_OBJECTS := $(addprefix $(OBJ_DIR)/ipc/,jsonchannel.o reply.o)

CPPFLAGS += -I$(VB_NATIVE_IPC_DIR)/include

ifdef VB_SHARED_BUILD
$(VB_NATIVE_IPC_LIBRARY): $(VB_NATIVE_IPC_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_NATIVE_IPC_OBJECTS)

$(OBJ_DIR)/ipc/%.o: $(VB_NATIVE_IPC_DIR)/src/%.cpp $(VB_NATIVE_IPC_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

-include $(VB_NATIVE_IPC_OBJECTS:.o=.d)
else
include $(VB_NATIVE_IPC_DIR)/../../build/shared.mk
$(eval $(call vb_shared_output,$(VB_NATIVE_IPC_LIBRARY)))
endif
