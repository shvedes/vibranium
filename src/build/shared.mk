# Consumer side of the shared native libraries. Each src/lib/<name>/build.mk
# includes this file and registers the outputs a component may link:
#
#   $(eval $(call vb_shared_output,$(VB_CLI_LIBRARY)))
#
# The library objects are compiled once, by src/build/shared-libs.mk with one
# canonical flag set, into VB_SHARED_DIR. A component receives a copy of the
# finished archives in its own OBJ_DIR, so its BUILD_DIR stays self-contained:
# it can be copied or published without the shared directory.
#
#   VB_SHARED_DIR   where the objects are compiled and kept. Defaults to the
#                   ignored src/lib/build, or $(BUILD_DIR)/shared when the
#                   checkout is read-only.
ifndef VB_SHARED_MK
VB_SHARED_MK := $(abspath $(lastword $(MAKEFILE_LIST)))
VB_SHARED_ROOT := $(abspath $(dir $(VB_SHARED_MK))/..)

ifeq ($(strip $(VB_SHARED_DIR)),)
VB_SHARED_DIR := $(if $(shell test -w '$(VB_SHARED_ROOT)/lib' && echo yes),$(VB_SHARED_ROOT)/lib/build,$(abspath $(BUILD_DIR))/shared)
endif

VB_SHARED_OUTPUTS :=
VB_SHARED_OBJ := $(abspath $(OBJ_DIR))
VB_SHARED_STAMP := $(VB_SHARED_OBJ)/.shared-libs
VB_SHARED_INPUTS := $(wildcard $(VB_SHARED_ROOT)/build/shared*.mk \
	$(addprefix $(VB_SHARED_ROOT)/lib/*/,build.mk src/*.cpp src/*.h include/vb/*/*.h))

# The lock serialises component builds that run at the same time. It is one
# recursive make, so it shares the caller's job slots.
define vb_shared_fetch
mkdir -p '$(VB_SHARED_OBJ)' '$(VB_SHARED_DIR)' && \
	flock '$(abspath $(VB_SHARED_DIR))/.lock' \
	$(MAKE) --no-print-directory \
	-C '$(VB_SHARED_ROOT)/lib' -f '$(VB_SHARED_ROOT)/build/shared-libs.mk' deliver \
	VB_SHARED_DIR='$(abspath $(VB_SHARED_DIR))' VB_SHARED_DEST='$(VB_SHARED_OBJ)' \
	VB_SHARED_WANTED='$(patsubst $(VB_SHARED_OBJ)/%,%,$(VB_SHARED_OUTPUTS))'
endef

$(VB_SHARED_STAMP): $(VB_SHARED_INPUTS)
	+@$(vb_shared_fetch)
	@touch $@

define vb_shared_output
ifeq ($$(filter $(abspath $(1)),$$(VB_SHARED_OUTPUTS)),)
VB_SHARED_OUTPUTS += $(abspath $(1))
$(1): $$(VB_SHARED_STAMP)
	+@test -e '$$@' || { $$(vb_shared_fetch); }
endif
endef
endif
