# Shared rules for a native component. A component Makefile sets COMPONENT_DIR
# before including this file, then declares the variables below. The update
# hook only calls `make metadata` and `make fingerprint`; it has no component
# names in it.
#
#   COMPONENT_ID                    stable id, used in installed paths
#   COMPONENT_PROTOCOL              IPC protocol, 0 when not applicable
#   COMPONENT_REQUIRED              1 aborts an update if it cannot be built
#   COMPONENT_PROBE                 1 runs the ready handshake during validation
#   COMPONENT_PROBE_ARGV            words passed to the probe binary (empty = bare run)
#   COMPONENT_EXECUTABLES           required executables under bin/
#   COMPONENT_OPTIONAL_EXECUTABLES  built only when their dependencies exist
#   COMPONENT_LIBRARIES             required private libraries under lib/
#   COMPONENT_BUNDLE                when set, the program name: vb-native
#                                   stages its helpers under libexec/<program>/
#                                   and its QML into the generation's shared
#                                   qml/ (with one Vibranium.Common copy)
#   COMPONENT_BUNDLE_QML            QML source dir, relative to COMPONENT_DIR;
#                                   its top-level entries are merged into the
#                                   generation qml/ and precompiled at install
#   COMPONENT_SOURCE_PATHS          paths hashed by fingerprint and build-fingerprint
#   PKG_DEPS, PKG_DEPS_OPTIONAL     pkg-config names hashed by the fingerprint
#   VB_FINGERPRINT_CPPFLAGS         caller flags before component -I additions

ifeq ($(strip $(COMPONENT_DIR)),)
$(error COMPONENT_DIR must be set before including src/build/component.mk)
endif

ifeq ($(strip $(COMPONENT_ID)),)
$(error COMPONENT_ID must be set before including src/build/component.mk)
endif

ifeq ($(strip $(COMPONENT_EXECUTABLES)),)
$(error COMPONENT_EXECUTABLES must name at least one executable)
endif

# Clang is the default toolchain (libstdc++, system linker; no
# -stdlib=libc++). `?=` cannot override GNU make's builtin g++/cc
# defaults, so only a still-default origin is replaced here; an explicit
# environment or command-line compiler still wins.
ifeq ($(origin CXX),default)
CXX := clang++
endif
ifeq ($(origin CC),default)
CC := clang
endif

NATIVE_ROOT ?= $(abspath $(COMPONENT_DIR)/../..)
BUILD_DIR ?= $(COMPONENT_DIR)/build
override BUILD_DIR := $(abspath $(BUILD_DIR))
BIN_DIR ?= $(BUILD_DIR)/bin
LIB_DIR ?= $(BUILD_DIR)/lib
OBJ_DIR ?= $(BUILD_DIR)/obj
# Read the single-source path homes; the fallback keeps synthetic test
# component trees (which copy only component.mk) on the baseline layout.
VB_PATH_CONF := $(NATIVE_ROOT)/../tools/path-constants.conf
VB_PATH_VAL = $(shell awk -F= -v k="$(1)" '$$1==k {print $$2; exit}' '$(VB_PATH_CONF)' 2>/dev/null)
VB_COMMON_QML := $(or $(VB_PATH_VAL,COMMON_QML),src/ui-kit/Vibranium/Common)
VB_SHELL_ASSETS := $(or $(VB_PATH_VAL,SHELL_ASSETS),shell/assets)
VB_SYSTEMD_USER := $(or $(VB_PATH_VAL,DATA_SYSTEMD_USER),data/system/systemd/user)
VB_ICON_ASSETS_SRC := $(NATIVE_ROOT)/../$(VB_SHELL_ASSETS)/icons
VB_ASSET_STAGE := $(BUILD_DIR)/share/vibranium/icons

COMPONENT_PROTOCOL ?= 0
COMPONENT_REQUIRED ?= 1
COMPONENT_PROBE ?= 0
COMPONENT_PROBE_ARGV ?=
COMPONENT_OPTIONAL_EXECUTABLES ?=
COMPONENT_LIBRARIES ?=
COMPONENT_BUNDLE ?=
COMPONENT_BUNDLE_QML ?=
COMPONENT_SOURCE_PATHS ?= .
PKG_DEPS ?=
PKG_DEPS_OPTIONAL ?=
VB_CXX_STD ?= c++23
VB_FINGERPRINT_CPPFLAGS ?= $(CPPFLAGS)

PKG_CONFIG ?= pkg-config
AR ?= ar

.PHONY: metadata fingerprint build-fingerprint stage-assets

all: stage-assets

# Dev builds resolve assets through the same <build>/share/vibranium layout
# as an installed generation. Synthetic test components may have no checkout
# assets next to them, so a missing source is not fatal.
stage-assets:
	@mkdir -p $(BUILD_DIR)/share/vibranium
	@if [ -d "$(VB_ICON_ASSETS_SRC)" ]; then \
		rm -rf "$(VB_ASSET_STAGE)"; \
		cp -a "$(VB_ICON_ASSETS_SRC)" "$(VB_ASSET_STAGE)"; \
	fi

# One key=value per line. The Bash hook parses this; it never reads the
# Makefile directly. Unknown keys are ignored by the parser so a future
# component can add diagnostics without breaking an older hook.
metadata:
	@printf 'id=%s\n' '$(COMPONENT_ID)'
	@printf 'protocol=%s\n' '$(COMPONENT_PROTOCOL)'
	@printf 'required=%s\n' '$(COMPONENT_REQUIRED)'
	@printf 'probe=%s\n' '$(COMPONENT_PROBE)'
	@printf 'probe_argv=%s\n' '$(COMPONENT_PROBE_ARGV)'
	@printf 'executables=%s\n' '$(COMPONENT_EXECUTABLES)'
	@printf 'optional_executables=%s\n' '$(COMPONENT_OPTIONAL_EXECUTABLES)'
	@printf 'libraries=%s\n' '$(COMPONENT_LIBRARIES)'
	@printf 'bundle=%s\n' '$(COMPONENT_BUNDLE)'
	@printf 'bundle_qml=%s\n' '$(COMPONENT_BUNDLE_QML)'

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
#
# `fingerprint` is the full component identity for generation ids and test
# artifacts: every source file except documentation and caches, plus QML,
# icons and shared QML. `build-fingerprint` covers only compiled inputs
# (C/C++ sources and headers, Makefiles and build fragments, generated-code
# inputs, systemd units and the toolchain) and drives build reuse, so docs,
# QML or test data changes never recompile an unchanged binary.
fingerprint: FINGERPRINT_MODE := all
build-fingerprint: FINGERPRINT_MODE := build

fingerprint build-fingerprint:
	@printf 'id=%s\n' '$(COMPONENT_ID)'
	@printf 'protocol=%s\n' '$(COMPONENT_PROTOCOL)'
	@printf 'required=%s\n' '$(COMPONENT_REQUIRED)'
	@printf 'probe=%s\n' '$(COMPONENT_PROBE)'
	@printf 'probe_argv=%s\n' '$(COMPONENT_PROBE_ARGV)'
	@printf 'executables=%s\n' '$(COMPONENT_EXECUTABLES)'
	@printf 'optional_executables=%s\n' '$(COMPONENT_OPTIONAL_EXECUTABLES)'
	@printf 'libraries=%s\n' '$(COMPONENT_LIBRARIES)'
	@printf 'bundle=%s\n' '$(COMPONENT_BUNDLE)'
	@printf 'bundle_qml=%s\n' '$(COMPONENT_BUNDLE_QML)'
	@printf 'arch=%s\n' "$$(uname -m)"
	@printf 'cxx=%s\n' "$$($(CXX) -dumpmachine) $$($(CXX) --version | head -n1)"
	@printf 'flags=%s\n' "$$(cppflags='$(CPPFLAGS)'; c_dir='$(COMPONENT_DIR)'; n_root='$(NATIVE_ROOT)'; \
	relp() { printf '%s' "$$1" | sed "s|$$c_dir|component:|g; s|$$n_root|src:|g"; }; \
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
					"$$n_root") rd='src:.' ;; \
					"$$n_root"/*) rd="src:$${rd#"$$n_root"/}" ;; \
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
	@if $(PKG_CONFIG) --exists Qt6Qml 2>/dev/null; then \
		printf 'qt6-declarative=%s\n' "$$($(PKG_CONFIG) --modversion Qt6Qml)"; \
	else \
		printf 'qt6-declarative=absent\n'; \
	fi
	@cd '$(COMPONENT_DIR)' || exit 1; \
	mode='$(FINGERPRINT_MODE)'; \
	list_sources() { \
		if [ "$$mode" = build ]; then \
			find $(COMPONENT_SOURCE_PATHS) -type d \( -name build -o -name __pycache__ \) -prune -o \
				-type "$$1" \( -name '*.c' -o -name '*.cc' -o -name '*.cpp' -o -name '*.cxx' \
					-o -name '*.h' -o -name '*.hh' -o -name '*.hpp' -o -name '*.hxx' \
					-o -name '*.ipp' -o -name '*.inl' \
					-o -name 'Makefile' -o -name 'GNUmakefile' -o -name 'makefile' -o -name '*.mk' \
					-o -name '*.xml' -o -name '*.qrc' \
					-o -name '*.service' -o -name '*.service.in' -o -name '*.path' -o -name '*.timer' \
					-o \( -path '*/assets/*' ! -path '*/qml/*' \) \) -print0; \
		else \
			find $(COMPONENT_SOURCE_PATHS) -type d \( -name build -o -name __pycache__ \) -prune -o \
				-type "$$1" ! -name '*.md' ! -name '*.pyc' ! -name '.gitignore' -print0; \
		fi; \
	}; \
	reg=$$(list_sources f | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1); \
	links=$$(list_sources l | LC_ALL=C sort -z | tr '\0' '\n' | while IFS= read -r link; do \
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
	fi; \
	units=$$(for svc in '$(COMPONENT_DIR)'/share/*.service '$(COMPONENT_DIR)'/share/*.service.in; do \
		[ -f "$$svc" ] || continue; \
		unit=$$(sed -n 's/^SystemdService=//p' "$$svc" | head -n 1); \
		[ -n "$$unit" ] || continue; \
		for candidate in '$(NATIVE_ROOT)/../$(VB_SYSTEMD_USER)/'"$$unit" '$(COMPONENT_DIR)'/share/"$$unit"; do \
			[ -f "$$candidate" ] || continue; \
			printf '%s %s\n' "$${candidate##*/}" "$$(sha256sum < "$$candidate" | cut -d' ' -f1)"; \
			case "$$unit" in \
				*.service) \
					path_unit="$${unit%.service}.path"; \
					for candidate in '$(NATIVE_ROOT)/../$(VB_SYSTEMD_USER)/'"$$path_unit" '$(COMPONENT_DIR)'/share/"$$path_unit"; do \
						[ -f "$$candidate" ] || continue; \
						printf '%s %s\n' "$${candidate##*/}" "$$(sha256sum < "$$candidate" | cut -d' ' -f1)"; \
						break; \
					done ;; \
			esac; \
			break; \
		done; \
	done | LC_ALL=C sort); \
	if [ -n "$$units" ]; then \
		printf 'units=%s\n' "$$(printf '%s\n' "$$units" | sha256sum | cut -d' ' -f1)"; \
	fi
	@printf 'make=%s\n' "$$(make --version | head -n1)"
	@printf 'build=%s\n' "$$(cd '$(NATIVE_ROOT)' && sha256sum build/*.mk | sha256sum | cut -d' ' -f1)"
	@if [ '$(FINGERPRINT_MODE)' = all ]; then \
		if [ -d '$(VB_ICON_ASSETS_SRC)' ]; then \
			printf 'icons=%s\n' "$$(cd '$(NATIVE_ROOT)/..' && find '$(VB_SHELL_ASSETS)/icons' \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1)"; \
		else \
			printf 'icons=missing\n'; \
		fi; \
		if [ -n '$(COMPONENT_BUNDLE)' ]; then \
			if [ -d '$(NATIVE_ROOT)/../$(VB_COMMON_QML)' ]; then \
				printf 'common=%s\n' "$$(cd '$(NATIVE_ROOT)/..' && find '$(VB_COMMON_QML)' \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1)"; \
			else \
				printf 'common=missing\n'; \
			fi; \
			if [ -n '$(COMPONENT_BUNDLE_QML)' ]; then \
				if [ -d '$(COMPONENT_DIR)/$(COMPONENT_BUNDLE_QML)' ]; then \
					printf 'bundle_qml_src=%s\n' "$$(cd '$(COMPONENT_DIR)' && find '$(COMPONENT_BUNDLE_QML)' \( -type f -o -type l \) -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum | sha256sum | cut -d' ' -f1)"; \
				else \
					printf 'bundle_qml_src=missing\n'; \
				fi; \
			fi; \
		fi; \
	fi
