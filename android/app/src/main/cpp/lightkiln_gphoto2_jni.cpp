// lightkiln_gphoto2_jni.cpp
// JNI bridge to libgphoto2 for Android USB tethered capture.

#include <jni.h>
#include <android/log.h>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>
#include <gphoto2/gphoto2.h>
#include <gphoto2/gphoto2-port-info-list.h>
#include <gphoto2/gphoto2-version.h>

#define TAG "lightkiln-jni"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, TAG, __VA_ARGS__)

// ============================================================================
// Session state
// ============================================================================
namespace
{
    struct Session
    {
        GPContext *ctx = nullptr;
        Camera *cam = nullptr;
        int usb_fd = -1;
        std::mutex lock;
    };
    Session g_session;

    std::string jstr(JNIEnv *env, jstring js)
    {
        if (!js)
            return "";
        const char *c = env->GetStringUTFChars(js, nullptr);
        std::string s(c);
        env->ReleaseStringUTFChars(js, c);
        return s;
    }

    void log_err(const char *what, int code)
    {
        LOGE("%s: %d (%s)", what, code, gp_result_as_string(code));
    }

    void cleanup_locked()
    {
        if (g_session.cam)
        {
            gp_camera_unref(g_session.cam);
            g_session.cam = nullptr;
        }
        if (g_session.ctx)
        {
            gp_context_unref(g_session.ctx);
            g_session.ctx = nullptr;
        }
        if (g_session.usb_fd >= 0)
        {
            gp_port_usb_set_sys_device(-1);
            g_session.usb_fd = -1;
        }
    }
} // namespace

// ============================================================================
// JNI bindings — package: com.lightkiln.lightkiln.camera.GPhoto2Native
// ============================================================================
#define JNI_FN(ret, name) extern "C" JNIEXPORT ret JNICALL \
    Java_com_lightkiln_lightkiln_camera_GPhoto2Native_##name

// Smoke test
JNI_FN(jstring, nativeGetLibraryVersion)(JNIEnv *env, jclass)
{
    std::string out;
    const char **v = gp_library_version(GP_VERSION_VERBOSE);
    if (v)
    {
        out += "libgphoto2:";
        for (; *v; ++v)
        {
            out += "\n  ";
            out += *v;
        }
    }
    const char **p = gp_port_library_version(GP_VERSION_VERBOSE);
    if (p)
    {
        out += "\nlibgphoto2_port:";
        for (; *p; ++p)
        {
            out += "\n  ";
            out += *p;
        }
    }
    return env->NewStringUTF(out.c_str());
}

// Init — set CAMLIBS / IOLIBS, create context + camera object.
// Must be called BEFORE nativeOpenCamera each session.
JNI_FN(jint, nativeInit)(JNIEnv *env, jclass, jstring jcamlibs, jstring jiolibs)
{
    std::lock_guard<std::mutex> g(g_session.lock);

    std::string camlibs = jstr(env, jcamlibs);
    std::string iolibs = jstr(env, jiolibs);
    LOGI("nativeInit  CAMLIBS=%s  IOLIBS=%s", camlibs.c_str(), iolibs.c_str());
    setenv("CAMLIBS", camlibs.c_str(), 1);
    setenv("IOLIBS", iolibs.c_str(), 1);

    cleanup_locked();

    g_session.ctx = gp_context_new();
    if (!g_session.ctx)
    {
        LOGE("gp_context_new returned null");
        return GP_ERROR;
    }
    int ret = gp_camera_new(&g_session.cam);
    if (ret < GP_OK)
    {
        log_err("gp_camera_new", ret);
        gp_context_unref(g_session.ctx);
        g_session.ctx = nullptr;
        return ret;
    }
    LOGI("nativeInit OK");
    return GP_OK;
}

// Open camera using Android-supplied USB FD.
// Must call nativeInit first.
JNI_FN(jint, nativeOpenCamera)(JNIEnv *, jclass, jint usbFd)
{
    std::lock_guard<std::mutex> g(g_session.lock);
    LOGI("nativeOpenCamera fd=%d", usbFd);

    if (!g_session.cam || !g_session.ctx)
    {
        LOGE("Session not initialized");
        return GP_ERROR;
    }

    // Tell libgphoto2_port to use this FD instead of enumerating /dev/bus/usb
    int ret = gp_port_usb_set_sys_device(usbFd);
    if (ret < GP_OK)
    {
        log_err("gp_port_usb_set_sys_device", ret);
        return ret;
    }
    g_session.usb_fd = usbFd;

    // Initialize PTP session with the camera
    ret = gp_camera_init(g_session.cam, g_session.ctx);
    if (ret < GP_OK)
    {
        log_err("gp_camera_init", ret);
        gp_port_usb_set_sys_device(-1);
        g_session.usb_fd = -1;
        return ret;
    }

    LOGI("Camera opened");
    return GP_OK;
}

// Returns model name (e.g. "Panasonic DC-S5") or null if not connected.
JNI_FN(jstring, nativeGetCameraSummary)(JNIEnv *env, jclass)
{
    std::lock_guard<std::mutex> g(g_session.lock);
    if (!g_session.cam)
        return nullptr;
    CameraAbilities ab;
    if (gp_camera_get_abilities(g_session.cam, &ab) < GP_OK)
        return nullptr;
    return env->NewStringUTF(ab.model);
}

// Block up to timeoutMs waiting for next FILE_ADDED event.
// On capture, downloads file to outputDir and returns local path.
// Returns null on timeout, error, or other event types.
JNI_FN(jobject, nativeWaitForEvent)(JNIEnv *env, jclass, jint timeoutMs)
{
    Camera *cam;
    GPContext *ctx;
    {
        std::lock_guard<std::mutex> g(g_session.lock);
        if (!g_session.cam || !g_session.ctx)
            return nullptr;
        cam = g_session.cam;
        ctx = g_session.ctx;
    }

    jclass mapCls = env->FindClass("java/util/HashMap");
    jmethodID init = env->GetMethodID(mapCls, "<init>", "()V");
    jmethodID put = env->GetMethodID(mapCls, "put", "(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;");
    jobject map = env->NewObject(mapCls, init);

    auto putKV = [&](const char *k, const char *v)
    {
        jstring jk = env->NewStringUTF(k);
        jstring jv = env->NewStringUTF(v ? v : "");
        env->CallObjectMethod(map, put, jk, jv);
        env->DeleteLocalRef(jk);
        env->DeleteLocalRef(jv);
    };

    CameraEventType type = GP_EVENT_UNKNOWN;
    void *data = nullptr;
    int ret = gp_camera_wait_for_event(cam, timeoutMs, &type, &data, ctx);

    if (ret < GP_OK)
    {
        if (data)
            free(data);
        putKV("type", "error");
        putKV("code", std::to_string(ret).c_str());
        putKV("message", "Camera connection lost or I/O error");
        return map;
    }

    switch (type)
    {
    case GP_EVENT_TIMEOUT:
        putKV("type", "timeout");
        break;
    case GP_EVENT_FILE_ADDED:
    {
        auto *p = static_cast<CameraFilePath *>(data);
        putKV("type", "fileAdded");
        putKV("folder", p->folder);
        putKV("name", p->name);
        break;
    }
    case GP_EVENT_CAPTURE_COMPLETE:
        putKV("type", "captureComplete");
        break;
    case GP_EVENT_FOLDER_ADDED:
    {
        auto *p = static_cast<CameraFilePath *>(data);
        putKV("type", "folderAdded");
        putKV("folder", p->folder);
        break;
    }
    default:
        putKV("type", "other");
        break;
    }

    if (data)
        free(data);
    return map;
}

// Does the file at `path` hold exactly these bytes?
static bool same_content(const std::string &path, const char *data, size_t size)
{
    struct stat st;
    if (stat(path.c_str(), &st) != 0 || !S_ISREG(st.st_mode) || (uint64_t)st.st_size != size)
        return false;
    int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return false;
    std::vector<char> buf(1 << 18);
    size_t at = 0;
    while (at < size)
    {
        ssize_t n = read(fd, buf.data(), std::min(buf.size(), size - at));
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0 || memcmp(buf.data(), data + at, n) != 0)
            break;
        at += n;
    }
    close(fd);
    return at == size;
}

// Whether there is an edit file for the photo, also one of version 2.x with the old ending.
static bool has_edits(const std::string &path)
{
    struct stat st;
    return stat((path + ".lightkiln.json").c_str(), &st) == 0 || stat((path + ".e4pix.json").c_str(), &st) == 0;
}

// Writes the bytes to a new file in `dir`, never over an existing one: cameras reuse their file
// names after a counter reset or a card change. When the name is in use, a file with the same
// content is kept as it is, otherwise _1, _2, … goes in front of the extension. An edit file left
// behind by a photo that is gone counts as in use too: the new photo would open with its edits.
// Returns the path of the file, empty on failure (nothing is left behind then).
static std::string save_new_file(const std::string &dir, const std::string &name, const char *data, size_t size)
{
    std::string prefix = dir;
    if (!prefix.empty() && prefix.back() != '/')
        prefix += '/';
    const size_t dot = name.rfind('.');
    const bool has_ext = dot != std::string::npos && dot > 0;
    const std::string stem = has_ext ? name.substr(0, dot) : name;
    const std::string ext = has_ext ? name.substr(dot) : "";

    for (int n = 0;; n++)
    {
        const std::string path = prefix + stem + (n ? "_" + std::to_string(n) : "") + ext;
        struct stat st;
        if (has_edits(path) && stat(path.c_str(), &st) != 0)
            continue;
        int fd;
        do
            fd = open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
        while (fd < 0 && errno == EINTR);
        if (fd < 0)
        {
            if (errno == EEXIST)
            {
                if (same_content(path, data, size))
                    return path;
                continue;
            }
            LOGE("create %s: %s", path.c_str(), strerror(errno));
            return "";
        }

        size_t at = 0;
        int err = 0;
        while (at < size && !err)
        {
            ssize_t w = write(fd, data + at, size - at);
            if (w > 0)
                at += w;
            else if (w == 0 || errno != EINTR)
                err = w == 0 ? EIO : errno;
        }
        // EINTR: closed all the same, and every byte has been written
        if (close(fd) != 0 && errno != EINTR && !err)
            err = errno;
        if (!err)
            return path;
        LOGE("write %s: %s", path.c_str(), strerror(err));
        unlink(path.c_str());
        return "";
    }
}

JNI_FN(jstring, nativeDownloadFile)
(JNIEnv *env, jclass, jstring jfolder, jstring jname, jstring joutDir)
{
    std::string folder = jstr(env, jfolder);
    std::string name = jstr(env, jname);
    std::string outDir = jstr(env, joutDir);

    Camera *cam;
    GPContext *ctx;
    {
        std::lock_guard<std::mutex> g(g_session.lock);
        if (!g_session.cam || !g_session.ctx)
            return nullptr;
        cam = g_session.cam;
        ctx = g_session.ctx;
    }

    CameraFile *file = nullptr;
    if (gp_file_new(&file) < GP_OK)
        return nullptr;

    int ret;
    {
        std::lock_guard<std::mutex> g(g_session.lock);
        ret = gp_camera_file_get(cam, folder.c_str(), name.c_str(),
                                 GP_FILE_TYPE_NORMAL, file, ctx);
    }
    if (ret < GP_OK)
    {
        log_err("gp_camera_file_get", ret);
        gp_file_unref(file);
        return nullptr;
    }

    const char *data = nullptr;
    unsigned long size = 0;
    ret = gp_file_get_data_and_size(file, &data, &size);
    if (ret < GP_OK || !data)
    {
        log_err("gp_file_get_data_and_size", ret);
        gp_file_unref(file);
        return nullptr;
    }
    const std::string localPath = save_new_file(outDir, name, data, size);
    gp_file_unref(file);
    if (localPath.empty())
        return nullptr;

    LOGI("Saved → %s", localPath.c_str());
    return env->NewStringUTF(localPath.c_str());
}

// Optional: trigger capture remotely (camera button = passive tethering)
JNI_FN(jint, nativeTriggerCapture)(JNIEnv *, jclass)
{
    std::lock_guard<std::mutex> g(g_session.lock);
    if (!g_session.cam || !g_session.ctx)
        return GP_ERROR;
    CameraFilePath p;
    int ret = gp_camera_capture(g_session.cam, GP_CAPTURE_IMAGE, &p, g_session.ctx);
    if (ret < GP_OK)
        log_err("gp_camera_capture", ret);
    return ret;
}

JNI_FN(void, nativeCloseCamera)(JNIEnv *, jclass)
{
    std::lock_guard<std::mutex> g(g_session.lock);
    LOGI("nativeCloseCamera");
    if (g_session.cam && g_session.ctx)
    {
        int ret = gp_camera_exit(g_session.cam, g_session.ctx);
        if (ret < GP_OK)
        {
            LOGW("gp_camera_exit: %s (USB may already be detached)",
                 gp_result_as_string(ret));
        }
    }
    cleanup_locked();
}