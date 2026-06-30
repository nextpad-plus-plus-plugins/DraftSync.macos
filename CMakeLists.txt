cmake_minimum_required(VERSION 3.20)
project(DraftSync VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# Host plugin interface + Scintilla (read-only; NO host changes)
set(NPP_MACOS_DIR      "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")
set(SCINTILLA_INCLUDE  "${NPP_MACOS_DIR}/scintilla/include")

add_library(DraftSync SHARED src/DraftSync.mm)
target_include_directories(DraftSync PRIVATE ${NPP_PLUGIN_INCLUDE} ${SCINTILLA_INCLUDE})
target_link_libraries(DraftSync PRIVATE
    "-framework Cocoa"
    "-framework SystemConfiguration")   # SCDynamicStoreCopyComputerName (machine id)
target_compile_options(DraftSync PRIVATE
    -Wall -Wno-unused-parameter -fvisibility=hidden
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(DraftSync PROPERTIES PREFIX "" SUFFIX ".dylib")
target_link_options(DraftSync PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

# Install (real plugins dir). DraftSync ships no toolbar icon (the original's
# SetToolBarIcons() is a no-op), so only the dylib goes to the plugin root; the
# bundled reference docs go to resources/.
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/DraftSync")
install(TARGETS DraftSync DESTINATION "${PLUGIN_INSTALL_DIR}")
