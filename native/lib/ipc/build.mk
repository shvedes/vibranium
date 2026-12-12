# Static IPC helper. Include with BUILD_DIR (and optionally OBJ_DIR/LIB_DIR)
# already set by the component Makefile. Qt6Core remains a dynamic system
# dependency of the executable; the IPC code itself is linked into it.
VB_NATIVE_IPC_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib
VB_NATIVE_IPC_LIBRARY := $(LIB_DIR)/libvb-native-ipc.a
VB_NATIVE_IPC_OBJECTS := $(addprefix $(OBJ_DIR)/ipc/,jsonchannel.o reply.o)

CPPFLAGS += -I$(VB_NATIVE_IPC_DIR)/include

$(VB_NATIVE_IPC_LIBRARY): $(VB_NATIVE_IPC_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_NATIVE_IPC_OBJECTS)

$(OBJ_DIR)/ipc/%.o: $(VB_NATIVE_IPC_DIR)/src/%.cpp $(VB_NATIVE_IPC_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

-include $(VB_NATIVE_IPC_OBJECTS:.o=.d)
