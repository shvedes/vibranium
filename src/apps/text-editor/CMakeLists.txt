cmake_minimum_required(VERSION 3.21)
project(vibranium-text-editor LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)
set(CMAKE_AUTOUIC OFF)

find_package(Qt6 REQUIRED COMPONENTS Core Gui Qml Quick DBus Network Concurrent)
find_package(PkgConfig REQUIRED)
pkg_check_modules(HOST_DEPS REQUIRED IMPORTED_TARGET
    gio-2.0 gio-unix-2.0 libsystemd libpulse)

set(REPO_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../..")
set(LIB_ROOT "${REPO_ROOT}/src/lib")
set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/bin")

# Shared native libraries the standalone app links, built from source so the
# CMake project is a standalone proof for the Text Editor pilot.
add_library(vb-paths STATIC "${LIB_ROOT}/paths/src/paths.cpp")
target_include_directories(vb-paths PUBLIC "${LIB_ROOT}/paths/include")

add_library(vb-ipc STATIC
    "${LIB_ROOT}/ipc/src/jsonchannel.cpp"
    "${LIB_ROOT}/ipc/src/reply.cpp")
target_include_directories(vb-ipc PUBLIC "${LIB_ROOT}/ipc/include")
target_link_libraries(vb-ipc PUBLIC Qt6::Core)

add_library(vb-session STATIC
    "${LIB_ROOT}/session/src/scope.cpp"
    "${LIB_ROOT}/session/src/applicationadaptor.cpp"
    "${LIB_ROOT}/session/src/appcontrol.cpp"
    "${LIB_ROOT}/session/src/singleinstance.cpp"
    "${LIB_ROOT}/session/src/sessionservice.cpp"
    "${LIB_ROOT}/session/src/launchintent.cpp"
    "${LIB_ROOT}/session/src/presentation.cpp"
    "${LIB_ROOT}/session/include/vb/session/scope.h"
    "${LIB_ROOT}/session/include/vb/session/applicationadaptor.h"
    "${LIB_ROOT}/session/include/vb/session/appcontrol.h"
    "${LIB_ROOT}/session/include/vb/session/singleinstance.h"
    "${LIB_ROOT}/session/include/vb/session/sessionservice.h"
    "${LIB_ROOT}/session/include/vb/session/launchintent.h"
    "${LIB_ROOT}/session/include/vb/session/presentation.h")
target_include_directories(vb-session PUBLIC "${LIB_ROOT}/session/include")
target_link_libraries(vb-session PUBLIC Qt6::Core Qt6::Gui Qt6::DBus)

add_library(vb-portalclient STATIC
    "${LIB_ROOT}/portalclient/src/portalclient.cpp"
    "${LIB_ROOT}/portalclient/src/vbchooser.cpp"
    "${LIB_ROOT}/portalclient/include/vb/portalclient/portalclient.h"
    "${LIB_ROOT}/portalclient/include/vb/portalclient/vbchooser.h")
target_include_directories(vb-portalclient PUBLIC "${LIB_ROOT}/portalclient/include")
target_link_libraries(vb-portalclient PUBLIC Qt6::Core Qt6::Gui Qt6::DBus)

add_library(vb-daemonclient STATIC
    "${LIB_ROOT}/daemonclient/src/daemonclient.cpp"
    "${LIB_ROOT}/daemonclient/src/vbdaemonclient.cpp"
    "${LIB_ROOT}/daemonclient/include/vb/daemonclient/daemonclient.h"
    "${LIB_ROOT}/daemonclient/include/vb/daemonclient/vbdaemonclient.h")
target_include_directories(vb-daemonclient PUBLIC "${LIB_ROOT}/daemonclient/include")
target_link_libraries(vb-daemonclient PUBLIC vb-paths Qt6::Core Qt6::DBus Qt6::Qml)

add_library(vb-host STATIC
    "${LIB_ROOT}/host/src/vbhost.cpp"
    "${LIB_ROOT}/host/src/vbpaths.cpp"
    "${LIB_ROOT}/host/src/velapsedtimer.cpp"
    "${LIB_ROOT}/host/src/vprocess.cpp"
    "${LIB_ROOT}/host/src/vsocket.cpp"
    "${LIB_ROOT}/host/src/vfileview.cpp"
    "${LIB_ROOT}/host/src/vbappwindow.cpp"
    "${LIB_ROOT}/host/src/hostplugin.cpp"
    "${LIB_ROOT}/host/include/vb/host/vbhost.h"
    "${LIB_ROOT}/host/include/vb/host/vbpaths.h"
    "${LIB_ROOT}/host/include/vb/host/velapsedtimer.h"
    "${LIB_ROOT}/host/include/vb/host/vprocess.h"
    "${LIB_ROOT}/host/include/vb/host/vsocket.h"
    "${LIB_ROOT}/host/include/vb/host/vfileview.h"
    "${LIB_ROOT}/host/include/vb/host/vbappwindow.h"
    "${LIB_ROOT}/host/include/vb/host/hostplugin.h"
    "${LIB_ROOT}/host/include/vb/host/allocator.h")
target_include_directories(vb-host PUBLIC "${LIB_ROOT}/host/include")
target_link_libraries(vb-host PUBLIC
    vb-paths vb-session vb-portalclient vb-daemonclient
    Qt6::Core Qt6::Gui Qt6::Qml Qt6::Quick Qt6::DBus Qt6::Network Qt6::Concurrent
    PkgConfig::HOST_DEPS ${CMAKE_DL_LIBS})

set(TE_UNIT_SOURCES
    src/document.cpp
    src/fileio.cpp
    src/linediff.cpp
    src/history.cpp
    src/vim.cpp
    src/vimcommands.cpp
    src/vimkeys.cpp)
set(TE_SERVICE_SOURCES ${TE_UNIT_SOURCES} src/backendtypes.cpp src/service.cpp)

add_executable(vb-app-text-editor
    ${TE_SERVICE_SOURCES}
    app/main.cpp
    app/texteditorbridge.cpp
    app/texteditorbridge.h
    app/texteditorbackendbridge.cpp
    app/texteditorbackendapi.cpp
    app/texteditorbackendbridge.h)
target_include_directories(vb-app-text-editor PRIVATE src app)
target_link_libraries(vb-app-text-editor PRIVATE
    vb-host vb-session vb-portalclient vb-daemonclient vb-ipc vb-paths
    Qt6::Core Qt6::Gui Qt6::Qml Qt6::Quick Qt6::DBus Qt6::Network Qt6::Concurrent
    PkgConfig::HOST_DEPS)
target_compile_definitions(vb-app-text-editor PRIVATE VB_TE_CMAKE_QML_MODULE=1)

set(TE_QML_FILES
    qml/TextEditor/AppWindow.qml
    qml/TextEditor/Icons.qml
    qml/TextEditor/Paths.qml
    qml/TextEditor/ShellState.qml
    qml/TextEditor/TextEditorAppMenu.qml
    qml/TextEditor/TextEditorBackend.qml
    qml/TextEditor/TextEditorCanvasPaint.qml
    qml/TextEditor/TextEditorController.qml
    qml/TextEditor/TextEditorDialogs.qml
    qml/TextEditor/TextEditorFindBar.qml
    qml/TextEditor/TextEditorMutation.qml
    qml/TextEditor/TextEditorShortcuts.qml
    qml/TextEditor/TextEditorPipeline.qml
    qml/TextEditor/TextEditorSettingsPanel.qml
    qml/TextEditor/TextEditorStatusBar.qml
    qml/TextEditor/TextEditorSurface.qml
    qml/TextEditor/TextEditorTopBar.qml
    qml/TextEditor/TextEditorVimKeys.qml
    qml/TextEditor/TextEditorViewSettings.qml
    qml/TextEditor/TextEditorWindow.qml
    qml/TextEditor/VirtualTextEdit.qml
    qml/TextEditor/TextEditorBuffer.mjs
    qml/TextEditor/TextEditorKeys.js
    qml/TextEditor/TextEditorModel.mjs)
set_source_files_properties(
    qml/TextEditor/Paths.qml
    qml/TextEditor/ShellState.qml
    qml/TextEditor/Icons.qml
    qml/TextEditor/TextEditorBackend.qml
    PROPERTIES QT_QML_SINGLETON_TYPE TRUE)
foreach(qml_file IN LISTS TE_QML_FILES)
    get_filename_component(qml_name "${qml_file}" NAME)
    set_source_files_properties("${qml_file}" PROPERTIES
        QT_RESOURCE_ALIAS "${qml_name}")
endforeach()
qt_policy(SET QTP0001 NEW)
qt_add_qml_module(vb-app-text-editor
    URI TextEditor
    VERSION 1.0
    IMPORT_PATH "${REPO_ROOT}/src/ui-kit"
    QML_FILES ${TE_QML_FILES})

add_executable(te-unit tests/unit_main.cpp ${TE_UNIT_SOURCES})
target_include_directories(te-unit PRIVATE src)
target_link_libraries(te-unit PRIVATE Qt6::Core Qt6::Gui)

add_executable(te-backend-harness tests/backend_harness.cpp ${TE_SERVICE_SOURCES})
target_include_directories(te-backend-harness PRIVATE src)
target_link_libraries(te-backend-harness PRIVATE vb-ipc vb-paths Qt6::Core)

add_executable(te-bench tests/bench.cpp ${TE_UNIT_SOURCES})
target_include_directories(te-bench PRIVATE src)
target_link_libraries(te-bench PRIVATE Qt6::Core Qt6::Gui)

add_executable(te-grapheme tests/grapheme_main.cpp ${TE_UNIT_SOURCES})
target_include_directories(te-grapheme PRIVATE src)
target_link_libraries(te-grapheme PRIVATE Qt6::Core Qt6::Gui)

set_target_properties(te-unit te-backend-harness te-bench te-grapheme PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/tests")

# Dev-tree mirror of the bundle layout vb-native stages.
add_custom_target(stage-qml ALL
    COMMAND "${CMAKE_COMMAND}" -E rm -rf
        "${CMAKE_BINARY_DIR}/qml/TextEditor"
        "${CMAKE_BINARY_DIR}/qml/Vibranium/Common"
    COMMAND "${CMAKE_COMMAND}" -E make_directory "${CMAKE_BINARY_DIR}/qml/Vibranium"
    COMMAND "${CMAKE_COMMAND}" -E copy_directory
        "${CMAKE_CURRENT_SOURCE_DIR}/qml/TextEditor"
        "${CMAKE_BINARY_DIR}/qml/TextEditor"
    COMMAND "${CMAKE_COMMAND}" -E copy_directory
        "${REPO_ROOT}/src/ui-kit/Vibranium/Common"
        "${CMAKE_BINARY_DIR}/qml/Vibranium/Common"
    COMMAND "${CMAKE_COMMAND}" -E rm -rf
        "${CMAKE_BINARY_DIR}/share/vibranium/icons"
    COMMAND "${CMAKE_COMMAND}" -E copy_directory
        "${REPO_ROOT}/shell/assets/icons"
        "${CMAKE_BINARY_DIR}/share/vibranium/icons"
    COMMENT "Staging Text Editor QML, Vibranium.Common and icons")
add_dependencies(vb-app-text-editor stage-qml)

add_custom_target(check-qml-module
    COMMAND "${CMAKE_COMMAND}"
        "-DSOURCE_DIR=${CMAKE_CURRENT_SOURCE_DIR}"
        "-DBINARY_DIR=${CMAKE_BINARY_DIR}"
        -P "${CMAKE_CURRENT_SOURCE_DIR}/tests/check_qml_module.cmake"
    DEPENDS vb-app-text-editor)
add_custom_target(check COMMAND te-unit
    WORKING_DIRECTORY "${CMAKE_BINARY_DIR}")
add_dependencies(check te-unit check-qml-module)
