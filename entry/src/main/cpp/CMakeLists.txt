cmake_minimum_required(VERSION 3.5.0)
project(recon)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

include_directories(${NATIVERENDER_ROOT_PATH}
                    ${NATIVERENDER_ROOT_PATH}/include)

add_library(recon SHARED napi_init.cpp)

# HMS 侧 NDK 库（Spatial Recon / AR Engine）在 hms sysroot，默认搜索路径不含，
# 按 CMAKE_SYSROOT 推导 SDK 根后显式补上（本机 CLT 26 布局）。
get_filename_component(SDK_DEFAULT_DIR "${CMAKE_SYSROOT}/../../.." ABSOLUTE)
if(OHOS_ARCH STREQUAL "arm64-v8a")
    set(HMS_LIB_DIR "${SDK_DEFAULT_DIR}/hms/native/sysroot/usr/lib/aarch64-linux-ohos")
elseif(OHOS_ARCH STREQUAL "x86_64")
    set(HMS_LIB_DIR "${SDK_DEFAULT_DIR}/hms/native/sysroot/usr/lib/x86_64-linux-ohos")
endif()
if(DEFINED HMS_LIB_DIR)
    target_link_directories(recon PUBLIC ${HMS_LIB_DIR})
endif()

target_link_libraries(recon PUBLIC
    libace_napi.z.so
    libace_ndk.z.so
    libhilog_ndk.z.so
    libspatial_recon_ndk.z.so
    libarengine_ndk.z.so
    EGL
    GLESv3
)
