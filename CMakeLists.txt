cmake_minimum_required(VERSION 3.20)
project(NppMCP VERSION 1.0.2 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# Host plugin interface + Scintilla (read-only; NO host changes for Phase 1).
set(NPP_MACOS_DIR      "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")
set(SCINTILLA_INCLUDE  "${NPP_MACOS_DIR}/scintilla/include")

add_library(NppMCP SHARED
    src/PluginEntry.mm
    src/NppMcpServer.mm
    src/NppMcpCatalog.mm
    src/NppMcpController.mm
    src/NppMcpPanel.mm)

# Single source of truth for the plugin version: CMake's project version is
# baked into the dylib's current_version AND handed to the code (serverInfo,
# get_status) — the two can never drift again.
target_compile_definitions(NppMCP PRIVATE NPPMCP_VERSION_STR="${PROJECT_VERSION}")

target_include_directories(NppMCP PRIVATE
    ${CMAKE_SOURCE_DIR}/src
    ${NPP_PLUGIN_INCLUDE}
    ${SCINTILLA_INCLUDE})

target_link_libraries(NppMCP PRIVATE "-framework Cocoa")

target_compile_options(NppMCP PRIVATE
    -Wall -Wno-unused-parameter -fvisibility=hidden
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)

set_target_properties(NppMCP PROPERTIES PREFIX "" SUFFIX ".dylib")
target_link_options(NppMCP PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

# ── stdio↔HTTP bridge (Claude Desktop Tier 2) ────────────────────────────────
# A tiny standalone binary Claude Desktop spawns as a local MCP "command"
# server; it proxies stdio JSON-RPC to the localhost HTTP endpoint + bearer
# token. Parakeet writes it into claude_desktop_config.json. Release builds
# should Developer-ID sign + notarize it (it's an executable another app runs);
# a local ad-hoc/linker signature is fine for development.
add_executable(nextpad-mcp-bridge src/bridge/nextpad_mcp_bridge.mm)
set_target_properties(nextpad-mcp-bridge PROPERTIES
    OSX_ARCHITECTURES "arm64;x86_64")
target_compile_options(nextpad-mcp-bridge PRIVATE
    -Wall -Wno-unused-parameter -fobjc-arc)
target_link_libraries(nextpad-mcp-bridge PRIVATE "-framework Foundation")

# Dylib + toolbar icons. The host resolves a plugin's toolbar icon by probing
# the plugin dir (and its resources/ subdir) for toolbar.png / toolbar_dark.png,
# so these two files are all that's needed for a light/dark toolbar button.
# noisy-texture.webp backs the panel's textured background (loaded from the
# plugin dir at runtime — same asset/treatment as the Parakeet panel).
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/NppMCP")
install(TARGETS NppMCP DESTINATION "${PLUGIN_INSTALL_DIR}")
install(TARGETS nextpad-mcp-bridge RUNTIME DESTINATION "${PLUGIN_INSTALL_DIR}")
install(FILES "${CMAKE_SOURCE_DIR}/resources/toolbar.png"
              "${CMAKE_SOURCE_DIR}/resources/toolbar_dark.png"
              "${CMAKE_SOURCE_DIR}/resources/noisy-texture.webp"
        DESTINATION "${PLUGIN_INSTALL_DIR}")
