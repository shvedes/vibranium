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
# same as the live checkout with the same content. The flags hash covers
# LDLIBS and the expanded AR/MOC/READELF tools (name + first --version line,
# absent when unset/unrunnable; never fatal). Flag strings and CPPFLAGS
# -I/-isystem/-idirafter dirs are relativized under COMPONENT_DIR/NATIVE_ROOT
# (external dirs as-is) plus, per dir, sorted (name, sha256) of direct *.h
# files only:
# non-recursive, first 512 entries with the full count, missing = marker.
# Dirs outside COMPONENT_SOURCE_PATHS are covered only to that extent.
# Sources hash symlinks too: link path + target content for files, link
# path + readlink + direct entry names for dirs (never recursed).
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
	@printf 'flags=%s\n' "$$(cppflags='$(CPPFLAGS)'; c_dir='$(COMPONENT_DIR)'; n_root='$(NATIVE_ROOT)'; \
	relp() { printf '%s' "$$1" | sed "s|$$c_dir|component:|g; s|$$n_root|native:|g"; }; \
	vbfp=$$(relp '$(VB_FINGERPRINT_CPPFLAGS)'); vcxx=$$(relp '$(CXXFLAGS)'); vld=$$(relp '$(LDFLAGS)'); vlibs=$$(relp '$(LDLIBS)'); { \
		printf '%s\n' '$(CXX)' '$(CC)' '$(PKG_CONFIG)' "$$vcxx" "$$vld" "$$vbfp" "$$vlibs" '$(AR)' '$(MOC)' '$(READELF)'; \
		for t in '$(AR)' '$(MOC)' '$(READELF)'; do \
			if [ -n "$$t" ]; then \
				v=$$( $$t --version </dev/null 2>/dev/null | head -n 1); \
				[ -n "$$v" ] || v=noversion; \
				printf 'tool=%s|%s\n' "$$t" "$$v"; \
			else \
				printf 'tool=|absent\n'; \
			fi; \
		done; \
		set -f; set -- $$cppflags; prev=; seen=; \
		for tok in "$$@"; do \
			dir=; kind=; \
			case "$$prev" in -I) dir="$$tok"; kind=I ;; -isystem) dir="$$tok"; kind=isystem ;; -idirafter) dir="$$tok"; kind=idirafter ;; esac; \
			case "$$tok" in \
				-I?*) dir=$${tok#-I}; kind=I ;; \
				-isystem?*) dir=$${tok#-isystem}; kind=isystem ;; \
				-idirafter?*) dir=$${tok#-idirafter}; kind=idirafter ;; \
			esac; \
			prev="$$tok"; \
			if [ -n "$$dir" ]; then \
				rd="$$dir"; \
				case "$$rd" in \
					"$$c_dir") rd='component:.' ;; \
					"$$c_dir"/*) rd="component:$${rd#"$$c_dir"/}" ;; \
					"$$n_root") rd='native:.' ;; \
					"$$n_root"/*) rd="native:$${rd#"$$n_root"/}" ;; \
				esac; \
				printf 'include=%s:%s\n' "$$kind" "$$rd"; \
				case "|$$seen|" in \
					*"|$$rd|"*) ;; \
					*) seen="$${seen:+$$seen|}$$rd"; \
						if [ -d "$$dir" ]; then \
							hcount=$$(cd "$$dir" 2>/dev/null && find . -maxdepth 1 -type f -name '*.h' -print0 2>/dev/null | tr -cd '\0' | wc -c | tr -d ' '); \
							hbody=$$(cd "$$dir" 2>/dev/null && find . -maxdepth 1 -type f -name '*.h' -print0 2>/dev/null | LC_ALL=C sort -z | head -z -n 512 | xargs -0 -r sha256sum 2>/dev/null); \
							printf 'include-content=%s|%s|n=%s\n' "$$rd" "$$(printf '%s' "$$hbody" | sha256sum | cut -d' ' -f1)" "$$hcount"; \
						else \
							printf 'include-content=%s|missing\n' "$$rd"; \
						fi ;; \
				esac; \
			fi; \
		done; \
	} | sha256sum | cut -d' ' -f1)"
	@for p in $(PKG_DEPS) $(PKG_DEPS_OPTIONAL); do \
		if $(PKG_CONFIG) --exists "$$p" 2>/dev/null; then \
			printf 'pkg:%s=%s\n' "$$p" "$$($(PKG_CONFIG) --modversion "$$p")"; \
		else \
			printf 'pkg:%s=absent\n' "$$p"; \
		fi; \
	done
	@cd '$(COMPONENT_DIR)' && reg=$$(find $(COMPONENT_SOURCE_PATHS) -type d -name build -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1); \
	links=$$(find $(COMPONENT_SOURCE_PATHS) -type d -name build -prune -o -type l -print0 | LC_ALL=C sort -z | tr '\0' '\n' | while IFS= read -r link; do \
		if [ -f "$$link" ]; then \
			printf 'link-file %s %s\n' "$$link" "$$(sha256sum < "$$link" | cut -d' ' -f1)"; \
		elif [ -d "$$link" ]; then \
			printf 'link-dir %s %s %s\n' "$$link" "$$(readlink "$$link")" "$$(ls -A "$$link" 2>/dev/null | LC_ALL=C sort | tr '\n' ' ')"; \
		elif [ -e "$$link" ]; then \
			printf 'link-other %s %s\n' "$$link" "$$(readlink "$$link")"; \
		else \
			printf 'link-broken %s %s\n' "$$link" "$$(readlink "$$link")"; \
		fi; \
	done); \
	if [ -n "$$links" ]; then \
		printf 'source=%s\n' "$$(printf '%s\n%s\n' "$$reg" "$$links" | sha256sum | cut -d' ' -f1)"; \
	else \
		printf 'source=%s\n' "$$reg"; \
	fi
	@printf 'make=%s\n' "$$(make --version | head -n1)"
	@printf 'build=%s\n' "$$(cd '$(NATIVE_ROOT)' && sha256sum build/*.mk | sha256sum | cut -d' ' -f1)"
