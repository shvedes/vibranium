# Static supervised-worker helper. Include with BUILD_DIR (and optionally
# OBJ_DIR/LIB_DIR) already set by the component Makefile. Qt6Core remains a
# dynamic system dependency of the executable.
VB_WORKER_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
OBJ_DIR ?= $(BUILD_DIR)/obj
LIB_DIR ?= $(BUILD_DIR)/lib
VB_WORKER_LIBRARY := $(OBJ_DIR)/libvb-worker.a
VB_WORKER_OBJECTS := $(addprefix $(OBJ_DIR)/worker/,supervisedchild.o)

CPPFLAGS += -I$(VB_WORKER_DIR)/include

$(VB_WORKER_LIBRARY): $(VB_WORKER_OBJECTS)
	@mkdir -p $(@D)
	$(AR) rcs $@ $(VB_WORKER_OBJECTS)

$(OBJ_DIR)/worker/supervisedchild.o: $(VB_WORKER_DIR)/src/supervisedchild.cpp $(VB_WORKER_DIR)/build.mk
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -fPIC -MMD -MP -c -o $@ $<

-include $(VB_WORKER_OBJECTS:.o=.d)
