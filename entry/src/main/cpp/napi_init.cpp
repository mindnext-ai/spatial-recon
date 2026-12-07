/**
 * librecon.so — Spatial Recon Kit + AR Engine 原生桥。
 *
 * 生命周期（对齐官方 NDK 头文件 spatial_recon_interface.h）：
 *   HMS_SpatialRecon_IsSupport → CreateSession(workPath)
 *   → AR 会话泵帧 HMS_SpatialRecon_PushARFrame（必须在 StartSession 之前）
 *   → HMS_SpatialRecon_StartSession(writeInfo=PLY, finish 回调)
 *   → HMS_SpatialRecon_GetProgress 轮询 → DestroySession。
 * 全局单会话。AR 泵帧与预览渲染共用一条 AR 线程（Update 只能单线程调用）：
 * 每帧 Update 后先 PushARFrame，再用相机外纹理把预览画到 XComponent 表面。
 */
#include <atomic>
#include <cmath>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <unistd.h>

#include "napi/native_api.h"
#include <hilog/log.h>
#include <ace/xcomponent/native_interface_xcomponent.h>
#include <native_window/external_window.h>

#include <EGL/egl.h>
#include <GLES3/gl3.h>

#ifndef GL_TEXTURE_EXTERNAL_OES
#define GL_TEXTURE_EXTERNAL_OES 0x8D65
#endif

#include "spatial/spatial_recon_interface.h"
#include "ar/ar_engine_core.h"

#undef LOG_DOMAIN
#define LOG_DOMAIN 0x3201
#undef LOG_TAG
#define LOG_TAG "ReconNative"

namespace {

// ---------------- 全局状态 ----------------
std::mutex g_reconMutex;
HMS_SpatialRecon_Session *g_recon = nullptr;
AREngine_ARSession *g_ar = nullptr;
AREngine_ARFrame *g_arFrame = nullptr;
std::string g_workPath;
std::string g_modelFile; // 必须活过异步保存全程，writeInfo 指向它
HMS_SpatialRecon_ModelWriteInfo g_writeInfo;

std::thread g_arThread;
std::atomic<bool> g_threadRun {false};
std::atomic<bool> g_capturing {false};
std::atomic<int> g_framesPushed {0};
std::atomic<int> g_tracking {0}; // 0 未知 / 1 跟踪中 / 2 受限或丢失
std::mutex g_statsMutex;
bool g_buckets[36] = {false};
double g_centroid[3] = {0, 0, 0};
long g_centroidCount = 0;

// 预览表面（XComponent）
std::mutex g_surfaceMutex;
OHNativeWindow *g_window = nullptr;
uint64_t g_surfW = 0;
uint64_t g_surfH = 0;
uint64_t g_surfaceGen = 0;
std::atomic<bool> g_surfaceReady {false};
bool g_geomDirty = false;

// EGL / GL（仅 AR 线程访问）
EGLDisplay g_eglDisplay = EGL_NO_DISPLAY;
EGLConfig g_eglConfig = nullptr;
EGLContext g_eglContext = EGL_NO_CONTEXT;
EGLSurface g_eglSurface = EGL_NO_SURFACE;
GLuint g_camTexture = 0;
GLuint g_program = 0;
bool g_textureBound = false;
bool g_arPaused = false;

// Promise 兑现（重建 / 另存各一份）
struct PromiseSlot {
    std::mutex mutex;
    napi_deferred deferred = nullptr;
    napi_threadsafe_function tsfn = nullptr;
    bool active = false;
};
PromiseSlot g_rebuildSlot;
PromiseSlot g_saveSlot;

void ResolveInJs(napi_env env, napi_value jsCb, void *context, void *data) {
    auto *slot = static_cast<PromiseSlot *>(context);
    int status = static_cast<int>(reinterpret_cast<intptr_t>(data));
    if (slot == nullptr) {
        return;
    }
    napi_deferred deferred = nullptr;
    napi_threadsafe_function tsfn = nullptr;
    {
        std::lock_guard<std::mutex> lock(slot->mutex);
        deferred = slot->deferred;
        slot->deferred = nullptr;
        tsfn = slot->tsfn;
        slot->tsfn = nullptr;
        slot->active = false;
    }
    if (env != nullptr && deferred != nullptr) {
        napi_value result = nullptr;
        napi_create_int32(env, status, &result);
        napi_resolve_deferred(env, deferred, result);
    }
    if (tsfn != nullptr) {
        napi_release_threadsafe_function(tsfn, napi_tsfn_release);
    }
}

void NotifyFinish(PromiseSlot *slot, HMS_SpatialReconStatus status) {
    if (slot == nullptr) {
        return;
    }
    napi_threadsafe_function tsfn = nullptr;
    {
        std::lock_guard<std::mutex> lock(slot->mutex);
        if (!slot->active || slot->tsfn == nullptr) {
            return;
        }
        tsfn = slot->tsfn;
        slot->active = false;
    }
    napi_call_threadsafe_function(tsfn, reinterpret_cast<void *>(static_cast<intptr_t>(status)),
        napi_tsfn_blocking);
}

void OnReconFinished(HMS_SpatialReconStatus status) {
    OH_LOG_INFO(LOG_APP, "recon finished status=%{public}d", status);
    NotifyFinish(&g_rebuildSlot, status);
}

void OnSaveFinished(HMS_SpatialReconStatus status) {
    OH_LOG_INFO(LOG_APP, "save finished status=%{public}d", status);
    NotifyFinish(&g_saveSlot, status);
}

// ---------------- GL 预览 ----------------
const char *VERT_SRC = "#version 300 es\n"
                       "layout(location=0) in vec2 aPos;\n"
                       "layout(location=1) in vec2 aUv;\n"
                       "out vec2 vUv;\n"
                       "void main(){ vUv = aUv; gl_Position = vec4(aPos, 0.0, 1.0); }\n";
const char *FRAG_SRC = "#version 300 es\n"
                       "#extension GL_OES_EGL_image_external_essl3 : require\n"
                       "precision mediump float;\n"
                       "uniform samplerExternalOES uTex;\n"
                       "in vec2 vUv;\n"
                       "out vec4 fragColor;\n"
                       "void main(){ fragColor = texture(uTex, vUv); }\n";

GLuint CompileShader(GLenum type, const char *src) {
    GLuint shader = glCreateShader(type);
    glShaderSource(shader, 1, &src, nullptr);
    glCompileShader(shader);
    return shader;
}

void DestroyWindowSurface() {
    if (g_eglDisplay != EGL_NO_DISPLAY && g_eglSurface != EGL_NO_SURFACE) {
        eglMakeCurrent(g_eglDisplay, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        eglDestroySurface(g_eglDisplay, g_eglSurface);
        g_eglSurface = EGL_NO_SURFACE;
    }
}

void CleanupGl() {
    DestroyWindowSurface();
    if (g_eglDisplay != EGL_NO_DISPLAY) {
        if (g_eglContext != EGL_NO_CONTEXT) {
            eglDestroyContext(g_eglDisplay, g_eglContext);
            g_eglContext = EGL_NO_CONTEXT;
        }
        eglTerminate(g_eglDisplay);
        g_eglDisplay = EGL_NO_DISPLAY;
    }
    g_eglConfig = nullptr;
    g_program = 0;
    g_camTexture = 0;
    g_textureBound = false;
}

bool EnsureGlSurface(OHNativeWindow *win) {
    if (win == nullptr) {
        return false;
    }
    if (g_eglDisplay == EGL_NO_DISPLAY) {
        EGLDisplay display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
        if (display == EGL_NO_DISPLAY) {
            return false;
        }
        if (!eglInitialize(display, nullptr, nullptr)) {
            return false;
        }
        g_eglDisplay = display;
        const EGLint configAttribs[] = {EGL_SURFACE_TYPE, EGL_WINDOW_BIT, EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8,
            EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT, EGL_NONE};
        EGLint numConfigs = 0;
        if (!eglChooseConfig(g_eglDisplay, configAttribs, &g_eglConfig, 1, &numConfigs) ||
            numConfigs <= 0 || g_eglConfig == nullptr) {
            CleanupGl();
            return false;
        }
        const EGLint ctxAttribs[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
        g_eglContext = eglCreateContext(g_eglDisplay, g_eglConfig, EGL_NO_CONTEXT, ctxAttribs);
        if (g_eglContext == EGL_NO_CONTEXT) {
            CleanupGl();
            return false;
        }
    }
    DestroyWindowSurface();
    g_eglSurface =
        eglCreateWindowSurface(g_eglDisplay, g_eglConfig, reinterpret_cast<EGLNativeWindowType>(win), nullptr);
    if (g_eglSurface == EGL_NO_SURFACE) {
        return false;
    }
    if (!eglMakeCurrent(g_eglDisplay, g_eglSurface, g_eglSurface, g_eglContext)) {
        DestroyWindowSurface();
        return false;
    }
    if (g_program == 0) {
        GLuint vs = CompileShader(GL_VERTEX_SHADER, VERT_SRC);
        GLuint fs = CompileShader(GL_FRAGMENT_SHADER, FRAG_SRC);
        g_program = glCreateProgram();
        glAttachShader(g_program, vs);
        glAttachShader(g_program, fs);
        glLinkProgram(g_program);
        glDeleteShader(vs);
        glDeleteShader(fs);
    }
    if (g_camTexture == 0) {
        glGenTextures(1, &g_camTexture);
        glBindTexture(GL_TEXTURE_EXTERNAL_OES, g_camTexture);
        glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    }
    return true;
}

void DrawPreview(uint64_t surfW, uint64_t surfH) {
    if (g_eglSurface == EGL_NO_SURFACE || surfW == 0 || surfH == 0) {
        return;
    }
    glViewport(0, 0, static_cast<GLsizei>(surfW), static_cast<GLsizei>(surfH));
    glClearColor(0.016f, 0.027f, 0.059f, 1.0f); // 蓝黑底，与应用深色一致
    glClear(GL_COLOR_BUFFER_BIT);
    if (g_ar != nullptr && g_arFrame != nullptr && g_program != 0) {
        // 全屏四边形，UV 按显示方向逐帧变换
        const float uvsIn[8] = {0.0f, 1.0f, 1.0f, 1.0f, 0.0f, 0.0f, 1.0f, 0.0f};
        float uvsOut[8] = {0.0f, 1.0f, 1.0f, 1.0f, 0.0f, 0.0f, 1.0f, 0.0f};
        HMS_AREngine_ARFrame_TransformDisplayUvCoords(g_ar, g_arFrame, 8, uvsIn, uvsOut);
        const float verts[16] = {-1.0f, -1.0f, uvsOut[0], uvsOut[1], 1.0f, -1.0f, uvsOut[2], uvsOut[3],
            -1.0f, 1.0f, uvsOut[4], uvsOut[5], 1.0f, 1.0f, uvsOut[6], uvsOut[7]};
        glUseProgram(g_program);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_EXTERNAL_OES, g_camTexture);
        glUniform1i(glGetUniformLocation(g_program, "uTex"), 0);
        glEnableVertexAttribArray(0);
        glEnableVertexAttribArray(1);
        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(float), verts);
        glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 4 * sizeof(float), verts + 2);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        glDisableVertexAttribArray(0);
        glDisableVertexAttribArray(1);
    }
    eglSwapBuffers(g_eglDisplay, g_eglSurface);
}

// ---------------- AR 会话 ----------------
bool CreateArSession(napi_env env, uint64_t surfW, uint64_t surfH) {
    if (g_ar != nullptr) {
        return true;
    }
    AREngine_ARStatus st = HMS_AREngine_ARSession_Create(static_cast<void *>(env), nullptr, &g_ar);
    if (st != ARENGINE_SUCCESS || g_ar == nullptr) {
        OH_LOG_ERROR(LOG_APP, "ARSession_Create failed %{public}d", st);
        g_ar = nullptr;
        return false;
    }
    AREngine_ARConfig *config = nullptr;
    HMS_AREngine_ARConfig_Create(g_ar, &config);
    if (config != nullptr) {
        HMS_AREngine_ARConfig_SetARType(g_ar, config, ARENGINE_TYPE_WORLD);
        HMS_AREngine_ARSession_Configure(g_ar, config);
        HMS_AREngine_ARConfig_Destroy(config);
    }
    if (surfW > 0 && surfH > 0) {
        HMS_AREngine_ARSession_SetDisplayGeometry(g_ar, static_cast<AREngine_ARPoseType>(0),
            static_cast<int32_t>(surfW), static_cast<int32_t>(surfH));
    }
    HMS_AREngine_ARFrame_Create(g_ar, &g_arFrame);
    HMS_AREngine_ARSession_Resume(g_ar);
    g_arPaused = false;
    return true;
}

void UpdateCoverage(const float raw[7]) {
    double x = raw[4];
    double y = raw[5];
    double z = raw[6];
    std::lock_guard<std::mutex> lock(g_statsMutex);
    g_centroidCount++;
    double n = static_cast<double>(g_centroidCount);
    g_centroid[0] += (x - g_centroid[0]) / n;
    g_centroid[1] += (y - g_centroid[1]) / n;
    g_centroid[2] += (z - g_centroid[2]) / n;
    if (g_centroidCount < 10) {
        return;
    }
    double dx = x - g_centroid[0];
    double dz = z - g_centroid[2];
    if (std::sqrt(dx * dx + dz * dz) < 0.05) {
        return; // 离环绕中心太近，方位无意义
    }
    double deg = std::atan2(dx, dz) * 180.0 / 3.141592653589793;
    if (deg < 0) {
        deg += 360.0;
    }
    g_buckets[static_cast<int>(deg / 10.0) % 36] = true;
}

double CoverageRatio() {
    std::lock_guard<std::mutex> lock(g_statsMutex);
    int filled = 0;
    for (bool b : g_buckets) {
        if (b) {
            filled++;
        }
    }
    return filled / 36.0;
}

void ResetCoverageStats() {
    std::lock_guard<std::mutex> lock(g_statsMutex);
    g_centroidCount = 0;
    g_centroid[0] = g_centroid[1] = g_centroid[2] = 0;
    for (bool &b : g_buckets) {
        b = false;
    }
}

void ArThreadMain(napi_env env) {
    uint64_t boundGen = 0;
    while (g_threadRun.load()) {
        if (!g_capturing.load() && g_ar != nullptr && !g_arPaused) {
            HMS_AREngine_ARSession_Pause(g_ar);
            g_arPaused = true;
        }
        if (!g_surfaceReady.load()) {
            if (g_eglSurface != EGL_NO_SURFACE) {
                DestroyWindowSurface();
                boundGen = 0;
            }
            usleep(30 * 1000);
            continue;
        }
        uint64_t surfW = 0;
        uint64_t surfH = 0;
        bool geomDirty = false;
        bool surfaceValid = true;
        bool glOk = true;
        {
            std::lock_guard<std::mutex> lock(g_surfaceMutex);
            if (!g_surfaceReady.load() || g_window == nullptr) {
                surfaceValid = false;
            } else {
                surfW = g_surfW;
                surfH = g_surfH;
                if (g_surfaceGen != boundGen || g_eglSurface == EGL_NO_SURFACE) {
                    glOk = EnsureGlSurface(g_window);
                    if (glOk) {
                        boundGen = g_surfaceGen;
                    }
                }
                if (glOk && g_geomDirty) {
                    geomDirty = true;
                    g_geomDirty = false;
                }
            }
        }
        if (!surfaceValid) {
            usleep(30 * 1000);
            continue;
        }
        if (!glOk) {
            usleep(100 * 1000);
            continue;
        }
        if (g_capturing.load()) {
            if (g_ar == nullptr) {
                if (!CreateArSession(env, surfW, surfH)) {
                    usleep(500 * 1000); // 创建失败退避，避免日志刷屏
                }
            } else if (g_arPaused) {
                HMS_AREngine_ARSession_Resume(g_ar);
                g_arPaused = false;
            }
        }
        if (g_ar != nullptr && g_arFrame != nullptr && !g_arPaused) {
            if (geomDirty && surfW > 0 && surfH > 0) {
                HMS_AREngine_ARSession_SetDisplayGeometry(g_ar, static_cast<AREngine_ARPoseType>(0),
                    static_cast<int32_t>(surfW), static_cast<int32_t>(surfH));
            }
            if (!g_textureBound && g_camTexture != 0) {
                HMS_AREngine_ARSession_SetCameraGLTexture(g_ar, g_camTexture);
                g_textureBound = true;
            }
            AREngine_ARStatus st = HMS_AREngine_ARSession_Update(g_ar, g_arFrame);
            if (st == ARENGINE_SUCCESS) {
                AREngine_ARCamera *camera = nullptr;
                if (HMS_AREngine_ARFrame_AcquireCamera(g_ar, g_arFrame, &camera) == ARENGINE_SUCCESS &&
                    camera != nullptr) {
                    AREngine_ARTrackingState trackState = ARENGINE_TRACKING_STATE_STOPPED;
                    HMS_AREngine_ARCamera_GetTrackingState(g_ar, camera, &trackState);
                    g_tracking.store(trackState == ARENGINE_TRACKING_STATE_TRACKING ? 1 : 2);
                    if (trackState == ARENGINE_TRACKING_STATE_TRACKING && g_capturing.load()) {
                        bool pushed = false;
                        {
                            std::lock_guard<std::mutex> reconLock(g_reconMutex);
                            if (g_capturing.load() && g_recon != nullptr) {
                                pushed = HMS_SpatialRecon_PushARFrame(g_recon, g_ar, g_arFrame) ==
                                         SPATIAL_RECON_STATUS_SUCCESS;
                            }
                        }
                        if (pushed) {
                            g_framesPushed.fetch_add(1);
                        }
                        float identity[7] = {0, 0, 0, 1, 0, 0, 0};
                        AREngine_ARPose *pose = nullptr;
                        if (HMS_AREngine_ARPose_Create(g_ar, identity, 7, &pose) == ARENGINE_SUCCESS &&
                            pose != nullptr) {
                            if (HMS_AREngine_ARCamera_GetPose(g_ar, camera, pose) == ARENGINE_SUCCESS) {
                                float raw[7] = {0, 0, 0, 1, 0, 0, 0};
                                if (HMS_AREngine_ARPose_GetPoseRaw(g_ar, pose, raw, 7) ==
                                    ARENGINE_SUCCESS) {
                                    UpdateCoverage(raw);
                                }
                            }
                            HMS_AREngine_ARPose_Destroy(pose);
                        }
                    }
                    HMS_AREngine_ARCamera_Release(camera);
                }
            }
        }
        DrawPreview(surfW, surfH);
    }
    CleanupGl();
}

// ---------------- XComponent 回调 ----------------
void OnSurfaceCreated(OH_NativeXComponent *component, void *window) {
    std::lock_guard<std::mutex> lock(g_surfaceMutex);
    g_window = static_cast<OHNativeWindow *>(window);
    OH_NativeXComponent_GetXComponentSize(component, window, &g_surfW, &g_surfH);
    g_surfaceGen++;
    g_geomDirty = true;
    g_surfaceReady.store(true);
}

void OnSurfaceChanged(OH_NativeXComponent *component, void *window) {
    std::lock_guard<std::mutex> lock(g_surfaceMutex);
    OH_NativeXComponent_GetXComponentSize(component, window, &g_surfW, &g_surfH);
    g_geomDirty = true;
}

void OnSurfaceDestroyed(OH_NativeXComponent * /*component*/, void * /*window*/) {
    std::lock_guard<std::mutex> lock(g_surfaceMutex);
    g_surfaceReady.store(false);
    g_window = nullptr;
    g_surfaceGen++;
}

void DispatchTouchEvent(OH_NativeXComponent * /*component*/, void * /*window*/) {}

OH_NativeXComponent_Callback g_xcCallback = {OnSurfaceCreated, OnSurfaceChanged, OnSurfaceDestroyed,
    DispatchTouchEvent};

// ---------------- NAPI 工具 ----------------
napi_value MakeInt(napi_env env, int32_t value) {
    napi_value result = nullptr;
    napi_create_int32(env, value, &result);
    return result;
}

bool ReadStringArg(napi_env env, napi_value arg, std::string &out) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, arg, nullptr, 0, &len) != napi_ok) {
        return false;
    }
    out.resize(len);
    return napi_get_value_string_utf8(env, arg, &out[0], len + 1, &len) == napi_ok;
}

napi_value MakePromise(napi_env env, PromiseSlot *slot, const char *name) {
    napi_value promise = nullptr;
    napi_deferred newDeferred = nullptr;
    napi_create_promise(env, &newDeferred, &promise);
    napi_value jsFn = nullptr;
    // TSFN 的 JS 回调：由 ResolveInJs 直接兑现 deferred，这里给一个空函数占位
    napi_create_function(env, name, NAPI_AUTO_LENGTH,
        [](napi_env, napi_callback_info) -> napi_value { return nullptr; }, nullptr, &jsFn);
    napi_value resourceName = nullptr;
    napi_create_string_utf8(env, name, NAPI_AUTO_LENGTH, &resourceName);
    napi_threadsafe_function newTsfn = nullptr;
    napi_status tsfnStatus = napi_create_threadsafe_function(env, jsFn, nullptr, resourceName, 0, 1, nullptr,
        nullptr, slot, ResolveInJs, &newTsfn);
    if (tsfnStatus != napi_ok) {
        // TSFN 建不出来时 NotifyFinish 会静默丢弃，Promise 永不兑现，必须留日志
        OH_LOG_ERROR(LOG_APP, "create TSFN failed %{public}d", static_cast<int>(tsfnStatus));
        newTsfn = nullptr;
    }
    napi_deferred oldDeferred = nullptr;
    napi_threadsafe_function oldTsfn = nullptr;
    {
        std::lock_guard<std::mutex> lock(slot->mutex);
        oldDeferred = slot->deferred;
        oldTsfn = slot->tsfn;
        slot->deferred = newDeferred;
        slot->tsfn = newTsfn;
        slot->active = (newTsfn != nullptr);
    }
    if (oldDeferred != nullptr) {
        napi_value err = nullptr;
        napi_create_int32(env, SPATIAL_RECON_STATUS_STAGE_NOT_INITIALIZED, &err);
        napi_resolve_deferred(env, oldDeferred, err);
    }
    if (oldTsfn != nullptr) {
        napi_release_threadsafe_function(oldTsfn, napi_tsfn_release);
    }
    return promise;
}

// ---------------- NAPI 导出 ----------------
napi_value IsSupported(napi_env env, napi_callback_info /*info*/) {
    return MakeInt(env, static_cast<int32_t>(HMS_SpatialRecon_IsSupport(SPATIAL_RECON_MODEL_TYPE_GS)));
}

napi_value CreateSession(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string workPath;
    if (argc < 1 || !ReadStringArg(env, args[0], workPath)) {
        return MakeInt(env, SPATIAL_RECON_STATUS_INVALID_WORK_PATH);
    }
    g_capturing.store(false);
    NotifyFinish(&g_rebuildSlot, SPATIAL_RECON_STATUS_STAGE_NOT_INITIALIZED);
    NotifyFinish(&g_saveSlot, SPATIAL_RECON_STATUS_STAGE_NOT_INITIALIZED);
    std::lock_guard<std::mutex> reconLock(g_reconMutex);
    if (g_recon != nullptr) {
        // 单会话：新作品开始前先销毁旧会话（查看页的运镜导出须在此之前完成）
        HMS_SpatialRecon_DestroySession(g_recon);
        g_recon = nullptr;
    }
    g_workPath = workPath;
    HMS_SpatialReconStatus st = HMS_SpatialRecon_CreateSession(SPATIAL_RECON_MODEL_TYPE_GS, g_workPath.c_str(),
        &g_recon);
    return MakeInt(env, static_cast<int32_t>(st));
}

napi_value StartCapture(napi_env env, napi_callback_info /*info*/) {
    {
        std::lock_guard<std::mutex> reconLock(g_reconMutex);
        if (g_recon == nullptr) {
            return MakeInt(env, SPATIAL_RECON_STATUS_STAGE_NOT_INITIALIZED);
        }
    }
    g_framesPushed.store(0);
    g_tracking.store(0);
    ResetCoverageStats();
    g_capturing.store(true);
    if (!g_threadRun.load()) {
        g_threadRun.store(true);
        g_arThread = std::thread(ArThreadMain, env);
    }
    return MakeInt(env, SPATIAL_RECON_STATUS_SUCCESS);
}

napi_value StopCapture(napi_env env, napi_callback_info /*info*/) {
    g_capturing.store(false);
    return MakeInt(env, SPATIAL_RECON_STATUS_SUCCESS);
}

napi_value GetCaptureStats(napi_env env, napi_callback_info /*info*/) {
    napi_value obj = nullptr;
    napi_create_object(env, &obj);
    napi_value frames = nullptr;
    napi_value coverage = nullptr;
    napi_value tracking = nullptr;
    napi_create_int32(env, g_framesPushed.load(), &frames);
    napi_create_double(env, CoverageRatio(), &coverage);
    napi_create_int32(env, g_tracking.load(), &tracking);
    napi_set_named_property(env, obj, "framesPushed", frames);
    napi_set_named_property(env, obj, "coverage", coverage);
    napi_set_named_property(env, obj, "tracking", tracking);
    return obj;
}

napi_value StartRebuild(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    g_capturing.store(false);
    std::string modelFile;
    if (argc < 1 || !ReadStringArg(env, args[0], modelFile)) {
        napi_value promise = nullptr;
        napi_deferred deferred = nullptr;
        napi_create_promise(env, &deferred, &promise);
        napi_value err = nullptr;
        napi_create_int32(env, SPATIAL_RECON_STATUS_STAGE_NOT_INITIALIZED, &err);
        napi_resolve_deferred(env, deferred, err);
        return promise;
    }
    std::lock_guard<std::mutex> reconLock(g_reconMutex);
    if (g_recon == nullptr) {
        napi_value promise = nullptr;
        napi_deferred deferred = nullptr;
        napi_create_promise(env, &deferred, &promise);
        napi_value err = nullptr;
        napi_create_int32(env, SPATIAL_RECON_STATUS_STAGE_NOT_INITIALIZED, &err);
        napi_resolve_deferred(env, deferred, err);
        return promise;
    }
    g_modelFile = modelFile;
    napi_value promise = MakePromise(env, &g_rebuildSlot, "rebuildDone");
    g_writeInfo.longitude = 0.0f;
    g_writeInfo.latitude = 0.0f;
    g_writeInfo.audioFile = nullptr;
    g_writeInfo.modelFile = g_modelFile.c_str();
    g_writeInfo.modelFormat = SPATIAL_RECON_OUTPUT_FORMAT_PLY;
    HMS_SpatialReconStatus st = HMS_SpatialRecon_StartSession(g_recon, &g_writeInfo, OnReconFinished);
    OH_LOG_INFO(LOG_APP, "StartSession returned %{public}d", st);
    if (st != SPATIAL_RECON_STATUS_SUCCESS) {
        NotifyFinish(&g_rebuildSlot, st);
    }
    return promise;
}

napi_value GetProgress(napi_env env, napi_callback_info /*info*/) {
    float progress = 0.0f;
    HMS_SpatialReconStage stage = SPATIAL_RECON_STAGE_UNKNOWN;
    {
        std::lock_guard<std::mutex> reconLock(g_reconMutex);
        if (g_recon != nullptr) {
            HMS_SpatialRecon_GetProgress(g_recon, &progress, &stage);
        }
    }
    napi_value obj = nullptr;
    napi_create_object(env, &obj);
    napi_value p = nullptr;
    napi_value s = nullptr;
    napi_create_double(env, progress, &p);
    napi_create_int32(env, static_cast<int32_t>(stage), &s);
    napi_set_named_property(env, obj, "progress", p);
    napi_set_named_property(env, obj, "stage", s);
    return obj;
}

napi_value PauseSession(napi_env env, napi_callback_info /*info*/) {
    std::lock_guard<std::mutex> reconLock(g_reconMutex);
    if (g_recon == nullptr) {
        return MakeInt(env, SPATIAL_RECON_STATUS_STAGE_NOT_INITIALIZED);
    }
    return MakeInt(env, static_cast<int32_t>(HMS_SpatialRecon_PauseSession(g_recon)));
}

napi_value ResumeSession(napi_env env, napi_callback_info /*info*/) {
    std::lock_guard<std::mutex> reconLock(g_reconMutex);
    if (g_recon == nullptr) {
        return MakeInt(env, SPATIAL_RECON_STATUS_STAGE_NOT_INITIALIZED);
    }
    return MakeInt(env, static_cast<int32_t>(HMS_SpatialRecon_ResumeSession(g_recon)));
}

napi_value SetRunningMode(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    int32_t mode = 0;
    if (argc >= 1) {
        napi_get_value_int32(env, args[0], &mode);
    }
    std::lock_guard<std::mutex> reconLock(g_reconMutex);
    if (g_recon == nullptr) {
        return MakeInt(env, SPATIAL_RECON_STATUS_STAGE_NOT_INITIALIZED);
    }
    auto rm = mode == 1 ? SPATIAL_RECON_RUNNING_BACKGROUND_MODE : SPATIAL_RECON_RUNNING_FOREGROUND_MODE;
    return MakeInt(env, static_cast<int32_t>(HMS_SpatialRecon_SetRunningMode(g_recon, rm)));
}

napi_value SaveResult(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    std::string file;
    int32_t format = 0;
    if (argc >= 1) {
        ReadStringArg(env, args[0], file);
    }
    if (argc >= 2) {
        napi_get_value_int32(env, args[1], &format);
    }
    napi_value promise = MakePromise(env, &g_saveSlot, "saveDone");
    std::lock_guard<std::mutex> reconLock(g_reconMutex);
    if (g_recon == nullptr || file.empty()) {
        NotifyFinish(&g_saveSlot, SPATIAL_RECON_STATUS_STAGE_NOT_INITIALIZED);
        return promise;
    }
    g_modelFile = file; // 复用同一块长命内存；重建与另存不会并发（UI 串行）
    g_writeInfo.longitude = 0.0f;
    g_writeInfo.latitude = 0.0f;
    g_writeInfo.audioFile = nullptr;
    g_writeInfo.modelFile = g_modelFile.c_str();
    g_writeInfo.modelFormat =
        format == 1 ? SPATIAL_RECON_OUTPUT_FORMAT_MP4 : SPATIAL_RECON_OUTPUT_FORMAT_PLY;
    HMS_SpatialReconStatus st = HMS_SpatialRecon_SaveResultToFile(g_recon, &g_writeInfo, OnSaveFinished);
    if (st != SPATIAL_RECON_STATUS_SUCCESS) {
        NotifyFinish(&g_saveSlot, st);
    }
    return promise;
}

napi_value DestroySession(napi_env env, napi_callback_info /*info*/) {
    // 只销毁重建会话并停采集。AR 会话与泵帧线程保留到进程结束：
    // Update 可能是阻塞调用，强行 join 有挂死风险；线程在无表面时
    // 空转等待，下次采集直接 Resume 复用 AR 会话。
    g_capturing.store(false);
    NotifyFinish(&g_rebuildSlot, SPATIAL_RECON_STATUS_STAGE_NOT_INITIALIZED);
    NotifyFinish(&g_saveSlot, SPATIAL_RECON_STATUS_STAGE_NOT_INITIALIZED);
    int32_t result = SPATIAL_RECON_STATUS_SUCCESS;
    std::lock_guard<std::mutex> reconLock(g_reconMutex);
    if (g_recon != nullptr) {
        result = static_cast<int32_t>(HMS_SpatialRecon_DestroySession(g_recon));
        g_recon = nullptr;
    }
    return MakeInt(env, result);
}

napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"isSupported", nullptr, IsSupported, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"createSession", nullptr, CreateSession, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startCapture", nullptr, StartCapture, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopCapture", nullptr, StopCapture, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getCaptureStats", nullptr, GetCaptureStats, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startRebuild", nullptr, StartRebuild, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getProgress", nullptr, GetProgress, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"pauseSession", nullptr, PauseSession, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"resumeSession", nullptr, ResumeSession, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setRunningMode", nullptr, SetRunningMode, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"saveResult", nullptr, SaveResult, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"destroySession", nullptr, DestroySession, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);

    // 注册 XComponent 回调（采集页预览表面）
    napi_value xcExport = nullptr;
    if (napi_get_named_property(env, exports, OH_NATIVE_XCOMPONENT_OBJ, &xcExport) == napi_ok &&
        xcExport != nullptr) {
        OH_NativeXComponent *xcomponent = nullptr;
        if (napi_unwrap(env, xcExport, reinterpret_cast<void **>(&xcomponent)) == napi_ok &&
            xcomponent != nullptr) {
            OH_NativeXComponent_RegisterCallback(xcomponent, &g_xcCallback);
        }
    }
    return exports;
}

} // namespace

static napi_module g_reconModule = {.nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "recon",
    .nm_priv = nullptr,
    .reserved = {0}};

extern "C" __attribute__((constructor)) void RegisterReconModule(void) {
    napi_module_register(&g_reconModule);
}
