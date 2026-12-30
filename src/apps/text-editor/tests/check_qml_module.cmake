# Verify the CMake QML module output and typed bridge registration.
if(NOT DEFINED SOURCE_DIR OR NOT DEFINED BINARY_DIR)
    message(FATAL_ERROR "SOURCE_DIR and BINARY_DIR are required")
endif()

set(qmldir "${BINARY_DIR}/TextEditor/qmldir")
set(qmltypes "${BINARY_DIR}/TextEditor/vb-app-text-editor.qmltypes")

foreach(path IN ITEMS "${qmldir}" "${qmltypes}")
    if(NOT EXISTS "${path}")
        message(FATAL_ERROR "missing generated QML module metadata: ${path}")
    endif()
endforeach()

file(READ "${qmldir}" qmldir_text)
foreach(expected IN ITEMS
        "module TextEditor"
        "typeinfo vb-app-text-editor.qmltypes"
        "singleton TextEditorBackend 1.0 TextEditorBackend.qml")
    string(FIND "${qmldir_text}" "${expected}" pos)
    if(pos EQUAL -1)
        message(FATAL_ERROR "qmldir is missing '${expected}'")
    endif()
endforeach()

file(READ "${qmltypes}" qmltypes_text)
foreach(expected IN ITEMS
        "TextEditorNativeBackend"
        "name: \"openDoc\""
        "name: \"editDoc\""
        "name: \"saveDoc\"")
    string(FIND "${qmltypes_text}" "${expected}" pos)
    if(pos EQUAL -1)
        message(FATAL_ERROR "qmltypes is missing '${expected}'")
    endif()
endforeach()

file(READ "${SOURCE_DIR}/qml/TextEditor/TextEditorBackend.qml" backend_text)
if(backend_text MATCHES "request\\(\"")
    message(FATAL_ERROR "TextEditorBackend.qml still builds string requests")
endif()
if(NOT backend_text MATCHES "TextEditorNativeBackend")
    message(FATAL_ERROR "TextEditorBackend.qml does not use the typed singleton")
endif()

file(READ "${SOURCE_DIR}/app/main.cpp" main_text)
if(main_text MATCHES "setContextProperty\\(QStringLiteral\\(\"vbTextEditorBackend\"\\)")
    message(FATAL_ERROR "main.cpp still injects the backend context property")
endif()
message(STATUS "Text Editor QML module metadata and typed bridge registration OK")
