# Producer side of the shared native libraries: compiles the objects of the
# src/lib/<name>/build.mk fragments once and copies the requested outputs to a
# component. Components reach it through src/build/shared.mk; it is not meant
# to be run by hand.
#
#   VB_SHARED_DIR     object store shared by all components
#   VB_SHARED_DEST    the component's OBJ_DIR
#   VB_SHARED_WANTED  outputs to deliver, relative to both
#
# One flag set serves every component, so a library must not depend on a
# consumer's private defines or include paths. An option that a library really
# needs belongs in that library's build.mk.
#
# Objects live in a directory named after the toolchain, flags and package
# versions, so a compiler or Qt update, or a sanitizer build, never reuses
# objects from another configuration. Source and header edits are tracked by
# timestamps and the generated .d files inside that directory.
VB_SHARED_BUILD := 1
.DEFAULT_GOAL := deliver

ifeq ($(origin CXX),default)
CXX := clang++
endif
ifeq ($(origin CC),default)
CC := clang
endif
AR ?= ar
PKG_CONFIG ?= pkg-config
VB_CXX_STD ?= c++23

VB_SHARED_QT := Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent
CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
CPPFLAGS += $(shell $(PKG_CONFIG) --cflags $(VB_SHARED_QT) 2>/dev/null) -fPIC $(HARDENING_CPPFLAGS)

VB_SHARED_PKGS := $(VB_SHARED_QT) vips libmediainfo gio-2.0 gio-unix-2.0 libsystemd libpulse
VB_SHARED_KEY := $(shell { printf '%s\n' '$(CXX)' '$(CXXFLAGS)' '$(CPPFLAGS)' '$(LDFLAGS)' '$(AR)'; $(CXX) --version; \
	for p in $(VB_SHARED_PKGS); do echo "$$p"; $(PKG_CONFIG) --modversion "$$p"; done; } 2>/dev/null | \
	sha256sum | cut -c1-16)

override BUILD_DIR := $(VB_SHARED_DIR)/$(VB_SHARED_KEY)
override OBJ_DIR := $(BUILD_DIR)
override LIB_DIR := $(BUILD_DIR)/lib

# host/build.mk brings in paths, portalclient, daemonclient and session.
include $(addsuffix /build.mk,host ipc cli image lyrics mediainfo)

# Keep generated moc sources. Make would delete them as intermediates and then
# rebuild their objects for the next component, whose .d files name them.
.SECONDARY:

.PHONY: deliver
deliver: $(addprefix $(OBJ_DIR)/,$(VB_SHARED_WANTED))
	@for f in $(VB_SHARED_WANTED); do \
		mkdir -p "$$(dirname "$(VB_SHARED_DEST)/$$f")" && cp -f "$(OBJ_DIR)/$$f" "$(VB_SHARED_DEST)/$$f" || exit 1; \
	done
