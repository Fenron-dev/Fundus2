# Keep the Flutter registration code, but pin and verify the actual native
# artifacts before the video plugin is compiled. No modification of Pub cache.
cmake_minimum_required(VERSION 3.14)
set(MEDIA_KIT_LIBS_AVAILABLE ON PARENT_SCOPE)
set(plugin_src "${CMAKE_CURRENT_SOURCE_DIR}/../flutter/ephemeral/.plugin_symlinks/media_kit_libs_windows_video/windows")

function(fundus_runtime name url digest)
  set(archive "${CMAKE_BINARY_DIR}/${digest}.7z")
  file(DOWNLOAD "${url}" "${archive}" TLS_VERIFY ON EXPECTED_HASH "SHA256=${digest}" TIMEOUT 240)
  set(dir "${CMAKE_BINARY_DIR}/${name}")
  # Only remove a private extraction directory belonging to this build.
  file(REMOVE_RECURSE "${dir}")
  file(MAKE_DIRECTORY "${dir}")
  execute_process(COMMAND "${CMAKE_COMMAND}" -E tar xf "${archive}"
    WORKING_DIRECTORY "${dir}" RESULT_VARIABLE status)
  if(NOT status EQUAL 0)
    message(FATAL_ERROR "Could not extract ${name}")
  endif()
endfunction()

fundus_runtime(libmpv
  "https://github.com/shinchiro/mpv-winbuild-cmake/releases/download/20261210/mpv-dev-x86_64-20261210-git-afd386480c.7z"
  "9f7cb0c52e4e1297aa5ab2e33fe59273b81646a8d93b9361042d8d4c875d3af5")
fundus_runtime(ANGLE
  "https://github.com/alexmercerind/flutter-windows-ANGLE-OpenGL-ES/releases/download/v1.0.1/ANGLE.7z"
  "cc5911bb15d596fd5a2b362613ad35b7093b427117269a7359054a65746a5f9a")
file(COPY "${CMAKE_BINARY_DIR}/libmpv/include/mpv/" DESTINATION "${CMAKE_BINARY_DIR}/libmpv/include")
set(target media_kit_libs_windows_video_plugin)
add_library(${target} SHARED "${plugin_src}/media_kit_libs_windows_video_plugin_c_api.cpp")
apply_standard_settings(${target})
target_compile_definitions(${target} PRIVATE FLUTTER_PLUGIN_IMPL _DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR)
target_include_directories(${target} INTERFACE "${plugin_src}/include")
target_link_libraries(${target} PRIVATE flutter flutter_wrapper_plugin)
set(runtime_dlls "${CMAKE_BINARY_DIR}/libmpv/libmpv-2.dll")
foreach(dll d3dcompiler_47 libc++ libEGL libGLESv2 vk_swiftshader vulkan-1 zlib)
  list(APPEND runtime_dlls "${CMAKE_BINARY_DIR}/ANGLE/${dll}.dll")
endforeach()
set(media_kit_libs_windows_video_bundled_libraries "${runtime_dlls}" PARENT_SCOPE)
