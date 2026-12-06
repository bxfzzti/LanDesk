cmake_minimum_required(VERSION 3.20)
project(LanDeskWindowsClient LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

if(MSVC)
  # Static CRT (/MT) so LanDeskClient.exe needs zero external VC++ Redistributable DLLs
  set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
endif()

include(FetchContent)
set(ENABLE_TESTING OFF CACHE BOOL "" FORCE)
set(ENABLE_PROGRAMS OFF CACHE BOOL "" FORCE)
set(MBEDTLS_FATAL_WARNINGS OFF CACHE BOOL "" FORCE)

FetchContent_Declare(
  mbedtls
  GIT_REPOSITORY https://github.com/Mbed-TLS/mbedtls.git
  GIT_TAG        v3.6.2
  GIT_SHALLOW    TRUE
)
FetchContent_MakeAvailable(mbedtls)

add_library(landesk_core STATIC
  src/protocol_core.cpp
  src/tls_client.cpp
)
target_include_directories(landesk_core PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/src
  ${CMAKE_CURRENT_SOURCE_DIR}/../Shared
)
target_link_libraries(landesk_core PUBLIC
  mbedtls
  mbedx509
  mbedcrypto
)
if(WIN32)
  target_compile_definitions(landesk_core PUBLIC WIN32_LEAN_AND_MEAN NOMINMAX _CRT_SECURE_NO_WARNINGS)
  target_link_libraries(landesk_core PUBLIC ws2_32 bcrypt)
  target_compile_options(landesk_core PRIVATE /W4 /utf-8)
else()
  target_compile_options(landesk_core PRIVATE -Wall -Wextra)
endif()

if(WIN32)
  add_executable(LanDeskClient WIN32
    src/main_win.cpp
    src/config_store.cpp
    src/mdns_browser.cpp
    src/d3d11_renderer.cpp
    src/video_decoder.cpp
    src/audio_player.cpp
    src/clipboard_sync.cpp
    resources/app.rc
  )
  target_link_libraries(LanDeskClient PRIVATE
    landesk_core
    d3d11
    dxgi
    d3dcompiler
    mfplat
    mfuuid
    mf
    wmcodecdspuuid
    ole32
    oleaut32
    ws2_32
    iphlpapi
    comctl32
    shell32
    dwmapi
    bcrypt
  )
  target_compile_options(LanDeskClient PRIVATE /W4 /utf-8)
  # Ensure MSVC uses app.manifest from resources/app.rc rather than auto-generating a conflicting manifest
  set_target_properties(LanDeskClient PROPERTIES LINK_FLAGS "/MANIFEST:NO")

  add_executable(LanDeskClientTests
    src/tests_main.cpp
    src/d3d11_renderer.cpp
    src/video_decoder.cpp
  )
  target_link_libraries(LanDeskClientTests PRIVATE
    landesk_core
    d3d11
    dxgi
    d3dcompiler
    mfplat
    mfuuid
    mf
    wmcodecdspuuid
    ole32
    oleaut32
  )
  target_compile_options(LanDeskClientTests PRIVATE /W4 /utf-8)
else()
  add_executable(LanDeskInteropTest
    src/tests_main.cpp
  )
  target_link_libraries(LanDeskInteropTest PRIVATE landesk_core)
  target_compile_options(LanDeskInteropTest PRIVATE -Wall -Wextra)
endif()
