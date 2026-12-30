# Build-dependency checks for the native component Makefiles.
#
# vb-native asks every component for `make metadata`, `make fingerprint` and
# `make build-fingerprint` before it builds anything, and refreshes staged
# files with `make stage-assets` / `make stage-qml`. Those goals must keep
# working when a development package is missing, so the installer can describe
# the component and reuse an earlier build. The helpers below check build
# dependencies only for build goals, and stop make while it parses, before any
# compiler starts. A failure names the missing development files, the
# pkg-config modules, the Arch packages that provide them and the command that
# installs them.

# Goals that never compile. An empty MAKECMDGOALS means the default goal (all).
VB_NONBUILD_GOALS := metadata fingerprint build-fingerprint clean \
	stage-assets stage-qml stage-qml-plugin stage-daemon-assets \
	force-thumbnail-codecs live-acceptance

vb_is_build_requested = $(if $(filter-out $(VB_NONBUILD_GOALS),$(if $(MAKECMDGOALS),$(MAKECMDGOALS),all)),1,)

# The label shown in diagnostics: the component id when there is one, or the
# directory name for standalone library and test Makefiles.
vb_build_label = $(or $(COMPONENT_ID),$(notdir $(or $(COMPONENT_DIR),$(TEST_DIR),$(CURDIR))))

# A literal comma for text passed to a macro (a raw comma would end the
# argument).
vb_comma := ,

# $(call vb_require_pkg_config,<need>,<modules>,<packages>)
# <need>      development files the build needs, as shown in the message
# <modules>   pkg-config module names
# <packages>  Arch packages that provide them
define vb_require_pkg_config
$(if $(vb_is_build_requested),\
$(if $(shell command -v '$(firstword $(PKG_CONFIG))' >/dev/null 2>&1 && echo yes),,\
$(info $(vb_build_label) cannot be built: pkg-config was not found.)\
$(info Install pkg-config with: sudo pacman -S --needed pkgconf)\
$(error missing build dependencies for $(vb_build_label))\
)\
$(if $(shell $(PKG_CONFIG) --exists $(2) 2>/dev/null && echo yes),,\
$(info $(vb_build_label) cannot be built: missing $(1).)\
$(info pkg-config could not find: $(2))\
$(info Install the missing packages with:)\
$(info sudo pacman -S --needed $(3))\
$(error missing build dependencies for $(vb_build_label))\
))
endef

# $(call vb_require_command,<command>,<package>)
# Stop before compiling when a required build tool is missing.
define vb_require_command
$(if $(vb_is_build_requested),\
$(if $(shell command -v '$(firstword $(1))' >/dev/null 2>&1 && echo yes),,\
$(info $(vb_build_label) cannot be built: the $(1) tool was not found.)\
$(info Install the missing packages with:)\
$(info sudo pacman -S --needed $(2))\
$(error missing build dependencies for $(vb_build_label))\
))
endef

# $(call vb_require_file,<path>,<description>,<package>)
# Stop before compiling when a required source file (for example a Wayland
# protocol XML) is missing.
define vb_require_file
$(if $(vb_is_build_requested),\
$(if $(wildcard $(1)),,\
$(info $(vb_build_label) cannot be built: $(2) was not found at $(1).)\
$(info Install the missing packages with:)\
$(info sudo pacman -S --needed $(3))\
$(error missing build dependencies for $(vb_build_label))\
))
endef
