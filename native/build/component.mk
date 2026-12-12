# Shared rules for a native component. A component Makefile sets COMPONENT_DIR
# before including this file, then declares the variables below. The update
# hook only calls `make metadata` and `make fingerprint`; it has no component
# names in it.
#
#   COMPONENT_ID                    stable id, used in installed paths
#   COMPONENT_PROTOCOL              IPC protocol, 0 when not applicable
#   COMPONENT_REQUIRED              1 aborts an update if it cannot be built
#   COMPONENT_PROBE                 1 runs the ready handshake during validation
#   COMPONENT_EXECUTABLES           required executables under bin/
#   COMPONENT_OPTIONAL_EXECUTABLES  built only when their dependencies exist
#   COMPONENT_LIBRARIES             required private libraries under lib/
#   COMPONENT_SOURCE_PATHS          paths hashed by the fingerprint
#   PKG_DEPS, PKG_DEPS_OPTIONAL     pkg-config names hashed by the fingerprint
#   VB_FINGERPRINT_CPPFLAGS         caller flags before component -I additions

ifeq ($(strip $(COMPONENT_DIR)),)
$(error COMPONENT_DIR must be set before including native/build/component.mk)
endif

ifeq ($(strip $(COMPONENT_ID)),)
$(error COMPONENT_ID must be set before including native/build/component.mk)
endif

ifeq ($(strip $(COMPONENT_EXECUTABLES)),)
$(error COMPONENT_EXECUTABLES must name at least one executable)
endif

NATIVE_ROOT ?= $(abspath $(COMPONENT_DIR)/../..)
BUILD_DIR ?= $(COMPONENT_DIR)/build
override BUILD_DIR := $(abspath $(BUILD_DIR))
BIN_DIR ?= $(BUILD_DIR)/bin
LIB_DIR ?= $(BUILD_DIR)/lib
OBJ_DIR ?= $(BUILD_DIR)/obj

COMPONENT_PROTOCOL ?= 0
COMPONENT_REQUIRED ?= 1
COMPONENT_PROBE ?= 0
COMPONENT_OPTIONAL_EXECUTABLES ?=
COMPONENT_LIBRARIES ?=
COMPONENT_SOURCE_PATHS ?= .
PKG_DEPS ?=
PKG_DEPS_OPTIONAL ?=
VB_FINGERPRINT_CPPFLAGS ?= $(CPPFLAGS)

PKG_CONFIG ?= pkg-config
AR ?= ar

.PHONY: metadata fingerprint

# One key=value per line. The Bash hook parses this; it never reads the
# Makefile directly. Unknown keys are ignored by the parser so a future
# component can add diagnostics without breaking an older hook.
metadata:
	@printf 'id=%s\n' '$(COMPONENT_ID)'
	@printf 'protocol=%s\n' '$(COMPONENT_PROTOCOL)'
	@printf 'required=%s\n' '$(COMPONENT_REQUIRED)'
	@printf 'probe=%s\n' '$(COMPONENT_PROBE)'
	@printf 'executables=%s\n' '$(COMPONENT_EXECUTABLES)'
	@printf 'optional_executables=%s\n' '$(COMPONENT_OPTIONAL_EXECUTABLES)'
	@printf 'libraries=%s\n' '$(COMPONENT_LIBRARIES)'

# Path-independent invalidation inputs. The source hash uses paths relative to
# COMPONENT_DIR, so an archive at a different absolute path fingerprints the
# same as the live checkout with the same content. Expanded CPPFLAGS include
# absolute -I paths and are deliberately not hashed; the source and build-file
# hashes cover those inputs.
fingerprint:
	@printf 'id=%s\n' '$(COMPONENT_ID)'
	@printf 'protocol=%s\n' '$(COMPONENT_PROTOCOL)'
	@printf 'required=%s\n' '$(COMPONENT_REQUIRED)'
	@printf 'probe=%s\n' '$(COMPONENT_PROBE)'
	@printf 'executables=%s\n' '$(COMPONENT_EXECUTABLES)'
	@printf 'optional_executables=%s\n' '$(COMPONENT_OPTIONAL_EXECUTABLES)'
	@printf 'libraries=%s\n' '$(COMPONENT_LIBRARIES)'
	@printf 'arch=%s\n' "$$(uname -m)"
	@printf 'cxx=%s\n' "$$($(CXX) -dumpmachine) $$($(CXX) --version | head -n1)"
	@printf 'flags=%s\n' "$$(printf '%s\n' '$(CXX)' '$(CC)' '$(PKG_CONFIG)' '$(CXXFLAGS)' '$(LDFLAGS)' '$(VB_FINGERPRINT_CPPFLAGS)' | sha256sum | cut -d' ' -f1)"
	@for p in $(PKG_DEPS) $(PKG_DEPS_OPTIONAL); do \
		if $(PKG_CONFIG) --exists "$$p" 2>/dev/null; then \
			printf 'pkg:%s=%s\n' "$$p" "$$($(PKG_CONFIG) --modversion "$$p")"; \
		else \
			printf 'pkg:%s=absent\n' "$$p"; \
		fi; \
	done
	@printf 'source=%s\n' "$$(cd '$(COMPONENT_DIR)' && find $(COMPONENT_SOURCE_PATHS) -type d -name build -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1)"
	@printf 'build=%s\n' "$$(cd '$(NATIVE_ROOT)' && sha256sum build/component.mk | cut -d' ' -f1)"
