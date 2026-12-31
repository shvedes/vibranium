# Native Document Viewer application (org.vibranium.DocumentViewer): standalone MuPDF-backed
# document reader/editor. The engine lives in src/documentviewerdoc.cpp and is driven by
# DocumentViewerBridge on a worker thread; the window QML under qml/DocumentViewer is the UI.
# The MuPDF-linked bridge/engine build into a private plugin under libexec so the main
# executable starts without libmupdf and can report the missing package in its UI.
#
#   make                         build into ./build/{bin,obj} and stage
#                                the bundle QML under ./build/qml
#   make BUILD_DIR=...           build somewhere else (tests use a temp dir)
#   make clean                   remove this build directory

AR ?= ar
PKG_CONFIG ?= pkg-config
COMPONENT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
BUILD_DIR ?= $(COMPONENT_DIR)/build
include ../../build/deps.mk
MOC ?= $(firstword $(wildcard $(shell qmake6 -query QT_INSTALL_LIBEXECS 2>/dev/null)/moc \
                        $(shell qmake6 -query QT_INSTALL_BINS 2>/dev/null)/moc \
                        /usr/lib/qt6/libexec/moc /usr/lib/qt6/moc) moc)

QT_CFLAGS := $(shell $(PKG_CONFIG) --cflags Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
QT_LIBS := $(shell $(PKG_CONFIG) --libs Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent 2>/dev/null)
MUPDF_CFLAGS := $(shell $(PKG_CONFIG) --cflags mupdf 2>/dev/null)
MUPDF_LIBS := $(shell $(PKG_CONFIG) --libs mupdf 2>/dev/null)
# Optional: standard PDF certificate signatures (PKCS#7/CMS) use OpenSSL.
# Without it the app still builds and signs with typed/drawn signatures only.
OPENSSL_CFLAGS := $(shell $(PKG_CONFIG) --cflags openssl 2>/dev/null)
OPENSSL_LIBS := $(shell $(PKG_CONFIG) --libs openssl 2>/dev/null)

CXXFLAGS ?= -O2 -g -std=$(VB_CXX_STD) -Wall -Wextra -Wpedantic
HARDENING_CPPFLAGS := -fstack-protector-strong
ifneq ($(filter -O2% -O3% -Os%,$(CXXFLAGS)),)
HARDENING_CPPFLAGS += -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3
endif
HARDENING_LDFLAGS := -Wl,-z,relro,-z,now
CPPFLAGS += $(QT_CFLAGS) $(MUPDF_CFLAGS) -Isrc -Isrc/app -fPIC -MMD -MP $(HARDENING_CPPFLAGS)
LDFLAGS += $(HARDENING_LDFLAGS)
LDLIBS += $(QT_LIBS)
ENGINE_LDLIBS := $(QT_LIBS) $(MUPDF_LIBS)
ifneq ($(strip $(OPENSSL_LIBS)),)
CPPFLAGS += -DVB_DOCUMENT_VIEWER_HAVE_OPENSSL $(OPENSSL_CFLAGS)
ENGINE_LDLIBS += $(OPENSSL_LIBS)
endif

COMPONENT_ID := apps/document-viewer
COMPONENT_PROTOCOL := 1
COMPONENT_REQUIRED := 1
COMPONENT_PROBE := 1
COMPONENT_PROBE_ARGV := --probe
COMPONENT_EXECUTABLES := vb-app-document-viewer
COMPONENT_LIBRARIES :=
COMPONENT_BUNDLE := document-viewer
COMPONENT_BUNDLE_QML := qml
COMPONENT_SOURCE_PATHS := . ../../lib/host ../../lib/paths ../../lib/session ../../lib/portalclient ../../lib/daemonclient
PKG_DEPS := Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent mupdf
PKG_DEPS_OPTIONAL :=
VB_FINGERPRINT_CPPFLAGS := $(filter -D%,$(CPPFLAGS))

LIB_DIR := $(BUILD_DIR)/static

include ../../build/component.mk

$(call vb_require_pkg_config,Qt6 development files for the application and the shared host library,Qt6Core Qt6Gui Qt6Qml Qt6Quick Qt6DBus Qt6Network Qt6Concurrent,qt6-base qt6-declarative)
$(call vb_require_pkg_config,GIO$(vb_comma) systemd and PulseAudio development files for the shared host library,gio-2.0 gio-unix-2.0 libsystemd libpulse,glib2 systemd-libs libpulse)
$(call vb_require_pkg_config,MuPDF development files for the document engine plugin,mupdf,mupdf)

include ../../lib/host/build.mk
include ../../lib/session/build.mk

TARGET := $(BIN_DIR)/vb-app-document-viewer
ENGINE_PLUGIN := $(BUILD_DIR)/libexec/libvb-document-viewer-engine.so
OBJECTS := $(OBJ_DIR)/documentviewer/main.o
BRIDGE_MOC := $(OBJ_DIR)/documentviewer/moc_documentviewerbridge.cpp
BRIDGE_MOC_OBJ := $(OBJ_DIR)/documentviewer/moc_documentviewerbridge.o
ENGINE_OBJECTS := \
	$(OBJ_DIR)/documentviewer/documentviewerbridge.o \
	$(OBJ_DIR)/documentviewer/documentviewerdoc.o \
	$(OBJ_DIR)/documentviewer/documentviewerdoc_annotedit.o \
	$(OBJ_DIR)/documentviewer/documentviewerdoc_annotations.o \
	$(OBJ_DIR)/documentviewer/documentviewerdoc_io.o \
	$(OBJ_DIR)/documentviewer/documentviewerdoc_ocr.o \
	$(OBJ_DIR)/documentviewer/documentviewerdoc_redactions.o \
	$(OBJ_DIR)/documentviewer/documentviewerdoc_render.o \
	$(OBJ_DIR)/documentviewer/documentviewerdoc_shapes.o \
	$(OBJ_DIR)/documentviewer/documentviewerdoc_signatures.o \
	$(OBJ_DIR)/documentviewer/documentviewerdoc_text.o \
	$(OBJ_DIR)/documentviewer/documentviewerimage.o \
	$(OBJ_DIR)/documentviewer/documentviewerpdf.o \
	$(OBJ_DIR)/documentviewer/documentviewersigning.o \
	$(BRIDGE_MOC_OBJ) \
	$(OBJ_DIR)/documentviewer/documentviewerplugin.o
DEPS := $(OBJECTS:.o=.d) $(ENGINE_OBJECTS:.o=.d)

STAGE_QML := $(BUILD_DIR)/qml
COMMON_QML := $(NATIVE_ROOT)/../src/ui-kit/Vibranium/Common

.PHONY: all clean stage-qml
.DEFAULT_GOAL := all

all: $(TARGET) $(ENGINE_PLUGIN) stage-qml

$(TARGET): $(OBJECTS) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY)
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -o $@ $(OBJECTS) $(VB_HOST_LIBRARY) $(VB_SESSION_LIBRARY) $(VB_PORTALCLIENT_LIBRARY) $(VB_DAEMONCLIENT_LIBRARY) $(LDLIBS) -ldl

$(ENGINE_PLUGIN): $(ENGINE_OBJECTS) Makefile
	@mkdir -p $(@D)
	$(CXX) $(LDFLAGS) -shared -o $@ $(ENGINE_OBJECTS) $(ENGINE_LDLIBS)

$(OBJ_DIR)/documentviewer/main.o: app/main.cpp app/documentviewerplugin.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(OBJ_DIR)/documentviewer/documentviewerbridge.o: app/documentviewerbridge.cpp app/documentviewerbridge.h src/documentviewerdoc.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(OBJ_DIR)/documentviewer/%.o: src/%.cpp src/documentviewerdoc.h src/documentviewerpdf.h src/documentviewersigning.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(OBJ_DIR)/documentviewer/documentviewerplugin.o: app/documentviewerplugin.cpp app/documentviewerplugin.h app/documentviewerbridge.h src/documentviewerdoc.h Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

$(BRIDGE_MOC): app/documentviewerbridge.h Makefile
	@mkdir -p $(@D)
	$(MOC) -Iapp -Isrc $(QT_CFLAGS) $< -o $@

$(BRIDGE_MOC_OBJ): $(BRIDGE_MOC) Makefile
	@mkdir -p $(@D)
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) -c -o $@ $<

stage-qml:
	@mkdir -p $(STAGE_QML)/Vibranium
	rm -rf $(STAGE_QML)/DocumentViewer $(STAGE_QML)/Vibranium/Common
	cp -a $(COMPONENT_DIR)/qml/DocumentViewer $(STAGE_QML)/DocumentViewer
	cp -a $(COMMON_QML) $(STAGE_QML)/Vibranium/Common

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
