cmake_minimum_required(VERSION 3.20)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0" CACHE STRING "")
project(SCmapper LANGUAGES C CXX OBJC OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(SMTG_ENABLE_VST3_PLUGIN_EXAMPLES OFF CACHE BOOL "" FORCE)
set(SMTG_ENABLE_VST3_HOSTING_EXAMPLES OFF CACHE BOOL "" FORCE)
set(SMTG_ENABLE_VSTGUI_SUPPORT OFF CACHE BOOL "" FORCE)
set(SMTG_CREATE_PLUGIN_LINK OFF CACHE BOOL "" FORCE)
set(SMTG_RUN_VST_VALIDATOR OFF CACHE BOOL "" FORCE)

add_subdirectory(vst3sdk)

set(HOSTING ${CMAKE_CURRENT_SOURCE_DIR}/vst3sdk/public.sdk/source/vst/hosting)
set(APP_ICON ${CMAKE_CURRENT_SOURCE_DIR}/AppIcon.icns)
set_source_files_properties(${APP_ICON} PROPERTIES MACOSX_PACKAGE_LOCATION "Resources")
set(APP_GUIDE "${CMAKE_CURRENT_SOURCE_DIR}/SCmapper Guide.html")
set_source_files_properties("${APP_GUIDE}" PROPERTIES MACOSX_PACKAGE_LOCATION "Resources")

add_executable(SCmapper MACOSX_BUNDLE
    main.mm
    ${HOSTING}/module_mac.mm
    ${APP_ICON}
    "${APP_GUIDE}"
)

set_target_properties(SCmapper PROPERTIES
    MACOSX_BUNDLE_ICON_FILE "AppIcon.icns"
    MACOSX_BUNDLE_BUNDLE_NAME "SCmapper"
    MACOSX_BUNDLE_SHORT_VERSION_STRING "${SC_VERSION}"
    MACOSX_BUNDLE_BUNDLE_VERSION "${SC_BUILD}"
    MACOSX_BUNDLE_GUI_IDENTIFIER "dk.scmapper.app")

target_compile_options(SCmapper PRIVATE -fobjc-arc)
target_include_directories(SCmapper PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/vst3sdk)
target_link_libraries(SCmapper PRIVATE sdk_hosting sdk base pluginterfaces
    "-framework Cocoa" "-framework CoreFoundation")
