/*
 * x13s_face_hal.cpp
 *
 * Native Android 17 (AIDL V4) Biometrics Face HAL for the Lenovo ThinkPad X13s
 * (Qualcomm Snapdragon 8cx Gen 3 / sc8280xp) Windows Hello Infrared Camera
 * (OmniVision OV9734 via qcom-camss csiphy0 2PH combo mode + PM8350C IR flood LED).
 *
 * Implements:
 *   - android.hardware.biometrics.face.IFace/default (V4)
 *   - android.hardware.biometrics.face.ISession (V4, all 19 transactions)
 *   - android.hardware.biometrics.face.ISessionCallback (V4 client)
 *   - android.hardware.biometrics.common.ICancellationSignal (V4)
 *
 * ML Pipeline (via runtime-loaded /vendor/lib64/libonnxruntime.so):
 *   - Face Detection + 5-point landmarks: OpenCV Zoo YuNet (320x240)
 *   - 5-point Umeyama similarity alignment (112x112)
 *   - Face Embedding (128-D L2-normalized): OpenCV Zoo SFace
 *   - Hardware IR Anti-Spoofing: LED-OFF vs LED-ON (ir:flash-0 500mA strobe)
 *     face-region NIR reflectance delta check (rejects OLED/LCD screen spoofs).
 *
 * Security Tier:
 *   - SensorStrength::WEAK (Class 2) — suitable for screen unlock and weak
 *     BiometricPrompt without falsely claiming TEE-backed Class 3 Strong.
 */

#include <android/binder_ibinder.h>
#include <android/binder_parcel.h>
#include <android/binder_status.h>
#include <android/log.h>
#include <android/native_window.h>
#include <android/native_window_aidl.h>

#include "onnxruntime_c_api.h"

#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/media.h>
#include <linux/v4l2-mediabus.h>
#include <linux/v4l2-subdev.h>
#include <linux/videodev2.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <fstream>
#include <functional>
#include <memory>
#include <mutex>
#include <queue>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#define LOG_TAG "x13s_face_hal"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO,  LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN,  LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#define LOGD(...) __android_log_print(ANDROID_LOG_DEBUG, LOG_TAG, __VA_ARGS__)

#ifndef MEDIA_BUS_FMT_SGRBG10_1X10
#define MEDIA_BUS_FMT_SGRBG10_1X10 0x300a
#endif
#ifndef V4L2_PIX_FMT_SGRBG10P
#define V4L2_PIX_FMT_SGRBG10P v4l2_fourcc('p', 'G', 'A', 'A')
#endif

namespace {

// =============================================================================
// Runtime-resolved LLNDK libbinder_ndk.so symbols
// =============================================================================
using FnMarkVintfStability = void (*)(AIBinder*);
using FnAddService = binder_status_t (*)(AIBinder*, const char*);
using FnSetThreadPoolMax = bool (*)(uint32_t);
using FnJoinThreadPool = void (*)();
using FnStartThreadPool = void (*)();

struct BinderRuntime {
    FnMarkVintfStability markVintfStability = nullptr;
    FnAddService addService = nullptr;
    FnSetThreadPoolMax setThreadPoolMax = nullptr;
    FnJoinThreadPool joinThreadPool = nullptr;
    FnStartThreadPool startThreadPool = nullptr;

    bool init() {
        void* h = dlopen("libbinder_ndk.so", RTLD_NOW | RTLD_NOLOAD);
        if (!h) h = dlopen("libbinder_ndk.so", RTLD_NOW);
        if (!h) h = RTLD_DEFAULT;

        markVintfStability = reinterpret_cast<FnMarkVintfStability>(
            dlsym(h, "AIBinder_markVintfStability"));
        addService = reinterpret_cast<FnAddService>(
            dlsym(h, "AServiceManager_addService"));
        setThreadPoolMax = reinterpret_cast<FnSetThreadPoolMax>(
            dlsym(h, "ABinderProcess_setThreadPoolMaxThreadCount"));
        joinThreadPool = reinterpret_cast<FnJoinThreadPool>(
            dlsym(h, "ABinderProcess_joinThreadPool"));
        startThreadPool = reinterpret_cast<FnStartThreadPool>(
            dlsym(h, "ABinderProcess_startThreadPool"));

        if (!markVintfStability || !addService || !setThreadPoolMax || !joinThreadPool) {
            LOGE("Failed resolving libbinder_ndk symbols");
            return false;
        }
        return true;
    }
};

BinderRuntime g_binder;

// =============================================================================
// Android 17 Biometrics Face AIDL V4 / Common V4 Constants & Enums
// =============================================================================
constexpr const char* kDescIFace =
    "android.hardware.biometrics.face.IFace";
constexpr const char* kDescISession =
    "android.hardware.biometrics.face.ISession";
constexpr const char* kDescISessionCallback =
    "android.hardware.biometrics.face.ISessionCallback";
constexpr const char* kDescICancellationSignal =
    "android.hardware.biometrics.common.ICancellationSignal";
constexpr const char* kServiceInstance =
    "android.hardware.biometrics.face.IFace/default";

constexpr int32_t kFaceAidlVersion = 4;
constexpr const char* kFaceAidlHash =
    "c43fbb9be4a662cc9ace640dba21cccdb84c6c21";
constexpr int32_t kCommonAidlVersion = 4;
constexpr const char* kCommonAidlHash =
    "8a6cd86630181a4df6f20056259ec200ffe39209";

constexpr uint32_t kTxGetInterfaceVersion = FIRST_CALL_TRANSACTION + 0x00fffffe;
constexpr uint32_t kTxGetInterfaceHash    = FIRST_CALL_TRANSACTION + 0x00fffffd;

// IFace V4
constexpr uint32_t kTxFaceGetSensorProps = 1;
constexpr uint32_t kTxFaceCreateSession  = 2;

// ISession V4 (verified against Quartz android.hardware.biometrics.face-V4-ndk.so)
constexpr uint32_t kTxSessGenerateChallenge            = 1;
constexpr uint32_t kTxSessRevokeChallenge              = 2;
constexpr uint32_t kTxSessGetEnrollmentConfig          = 3;
constexpr uint32_t kTxSessEnroll                       = 4;
constexpr uint32_t kTxSessAuthenticate                 = 5;
constexpr uint32_t kTxSessDetectInteraction            = 6;
constexpr uint32_t kTxSessEnumerateEnrollments         = 7;
constexpr uint32_t kTxSessRemoveEnrollments            = 8;
constexpr uint32_t kTxSessGetFeatures                  = 9;
constexpr uint32_t kTxSessSetFeature                   = 10;
constexpr uint32_t kTxSessGetAuthenticatorId           = 11;
constexpr uint32_t kTxSessInvalidateAuthenticatorId    = 12;
constexpr uint32_t kTxSessResetLockout                 = 13;
constexpr uint32_t kTxSessClose                        = 14;
constexpr uint32_t kTxSessAuthenticateWithContext      = 15;
constexpr uint32_t kTxSessEnrollWithContext            = 16;
constexpr uint32_t kTxSessDetectInteractionWithContext = 17;
constexpr uint32_t kTxSessOnContextChanged             = 18;
constexpr uint32_t kTxSessEnrollWithOptions            = 19;

// ISessionCallback V4
constexpr uint32_t kCbOnChallengeGenerated        = 1;
constexpr uint32_t kCbOnChallengeRevoked          = 2;
constexpr uint32_t kCbOnAuthenticationFrame       = 3;
constexpr uint32_t kCbOnEnrollmentFrame           = 4;
constexpr uint32_t kCbOnError                     = 5;
constexpr uint32_t kCbOnEnrollmentProgress        = 6;
constexpr uint32_t kCbOnAuthenticationSucceeded   = 7;
constexpr uint32_t kCbOnAuthenticationFailed      = 8;
constexpr uint32_t kCbOnLockoutTimed              = 9;
constexpr uint32_t kCbOnLockoutCleared            = 11;
constexpr uint32_t kCbOnInteractionDetected       = 12;
constexpr uint32_t kCbOnEnrollmentsEnumerated     = 13;
constexpr uint32_t kCbOnFeaturesRetrieved         = 14;
constexpr uint32_t kCbOnFeatureSet                = 15;
constexpr uint32_t kCbOnEnrollmentsRemoved        = 16;
constexpr uint32_t kCbOnAuthenticatorIdRetrieved  = 17;
constexpr uint32_t kCbOnAuthenticatorIdInvalidated = 18;
constexpr uint32_t kCbOnSessionClosed             = 19;

// ICancellationSignal V4
constexpr uint32_t kTxCancel = 1;

enum class SensorStrength : int8_t { CONVENIENCE = 0, WEAK = 1, STRONG = 2 };
enum class FaceSensorType : int8_t { UNKNOWN = 0, RGB = 1, IR = 2 };
enum class Feature : int8_t { REQUIRE_ATTENTION = 0, REQUIRE_DIVERSE_POSES = 1, DEBUG = 2 };
enum class EnrollmentStage : int8_t {
    UNKNOWN = 0,
    FIRST_FRAME_RECEIVED = 1,
    WAITING_FOR_CENTERING = 2,
    HOLD_STILL_IN_CENTER = 3,
    ENROLLING_MOVEMENT_1 = 4,
    ENROLLING_MOVEMENT_2 = 5,
    ENROLLMENT_FINISHED = 6,
};
enum class AcquiredInfo : int8_t {
    UNKNOWN = 0,
    GOOD = 1,
    INSUFFICIENT = 2,
    TOO_BRIGHT = 3,
    TOO_DARK = 4,
    TOO_CLOSE = 5,
    TOO_FAR = 6,
    FACE_TOO_HIGH = 7,
    FACE_TOO_LOW = 8,
    FACE_TOO_RIGHT = 9,
    FACE_TOO_LEFT = 10,
    POOR_GAZE = 11,
    NOT_DETECTED = 12,
    TOO_MUCH_MOTION = 13,
    RECALIBRATE = 14,
    TOO_DIFFERENT = 15,
    TOO_SIMILAR = 16,
    PAN_TOO_EXTREME = 17,
    TILT_TOO_EXTREME = 18,
    ROLL_TOO_EXTREME = 19,
    FACE_OBSCURED = 20,
    START = 21,
    SENSOR_DIRTY = 22,
    VENDOR = 23,
    FIRST_FRAME_RECEIVED = 24,
    DARK_GLASSES_DETECTED = 25,
    MOUTH_COVERING_DETECTED = 26,
};
enum class FaceError : int8_t {
    UNKNOWN = 0,
    HW_UNAVAILABLE = 1,
    UNABLE_TO_PROCESS = 2,
    TIMEOUT = 3,
    NO_SPACE = 4,
    CANCELED = 5,
    UNABLE_TO_REMOVE = 6,
    VENDOR = 7,
    REENROLL_REQUIRED = 8,
};

constexpr int32_t kHwAuthTypeFace = 8; // HardwareAuthenticatorType::FACE (1 << 3)
constexpr int32_t kSensorId = 1;       // Fingerprint HAL uses sensorId 0

// Paths
constexpr const char* kIrActiveFlag = "/dev/.gbos-overlay/ir_active";
constexpr const char* kVcamFeedDev  = "/dev/x13s_vcam_feed";
constexpr const char* kIrFlashDir   = "/sys/class/leds/ir:flash-0";
constexpr const char* kTemplateDir  = "/data/vendor/face";
constexpr const char* kOrtLibPath      = "/vendor/lib64/libonnxruntime.so";
constexpr const char* kOrtLibFallback  = "/data/x13s-overlay/face/libonnxruntime.so";
constexpr const char* kYunetPath       = "/vendor/etc/face/face_detection_yunet_2023mar.onnx";
constexpr const char* kYunetFallback   = "/data/x13s-overlay/face/face_detection_yunet_2023mar.onnx";
constexpr const char* kSfacePath       = "/vendor/etc/face/face_recognition_sface_2021dec.onnx";
constexpr const char* kSfaceFallback   = "/data/x13s-overlay/face/face_recognition_sface_2021dec.onnx";

// Global binder classes
AIBinder_Class* g_clsFace = nullptr;
AIBinder_Class* g_clsSession = nullptr;
AIBinder_Class* g_clsSessionCallback = nullptr;
AIBinder_Class* g_clsCancelSignal = nullptr;

// =============================================================================
// Utility & Parceling Helpers
// =============================================================================
int64_t boottimeMs() {
    struct timespec ts {};
    clock_gettime(CLOCK_BOOTTIME, &ts);
    return static_cast<int64_t>(ts.tv_sec) * 1000LL + ts.tv_nsec / 1000000LL;
}

int64_t randomNonZeroInt64() {
    int64_t val = 0;
    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    for (int tries = 0; tries < 8 && val == 0; ++tries) {
        if (fd >= 0) {
            if (read(fd, &val, sizeof(val)) != sizeof(val)) val = 0;
        }
        if (val == 0) {
            val = (boottimeMs() << 17) ^ static_cast<int64_t>(getpid() * 0x9e3779b97f4a7c15ULL);
        }
    }
    if (fd >= 0) close(fd);
    return val;
}

binder_status_t writeString(AParcel* p, const std::string& s) {
    return AParcel_writeString(p, s.c_str(), static_cast<int32_t>(s.size()));
}

binder_status_t beginParcelable(AParcel* p, int32_t* startPos) {
    *startPos = AParcel_getDataPosition(p);
    return AParcel_writeInt32(p, 0);
}

binder_status_t endParcelable(AParcel* p, int32_t startPos) {
    int32_t endPos = AParcel_getDataPosition(p);
    binder_status_t rc = AParcel_setDataPosition(p, startPos);
    if (rc != STATUS_OK) return rc;
    rc = AParcel_writeInt32(p, endPos - startPos);
    if (rc != STATUS_OK) return rc;
    return AParcel_setDataPosition(p, endPos);
}

binder_status_t skipParcelable(const AParcel* in) {
    int32_t startPos = AParcel_getDataPosition(in);
    int32_t size = 0;
    binder_status_t rc = AParcel_readInt32(in, &size);
    if (rc != STATUS_OK) return rc;
    if (size < 4 || startPos > INT32_MAX - size) return STATUS_BAD_VALUE;
    return AParcel_setDataPosition(in, startPos + size);
}

struct HardwareAuthToken {
    int64_t challenge = 0;
    int64_t userId = 0;
    int64_t authenticatorId = 0;
    int32_t authenticatorType = 0;
    int64_t timestampMs = 0;
    std::vector<uint8_t> mac;

    static bool readByteAlloc(void* arr, int32_t len, int8_t** outBuf) {
        auto* v = static_cast<std::vector<uint8_t>*>(arr);
        if (len < 0) { v->clear(); *outBuf = nullptr; return true; }
        v->resize(static_cast<size_t>(len));
        *outBuf = reinterpret_cast<int8_t*>(v->data());
        return true;
    }

    binder_status_t readFromParcel(const AParcel* in) {
        int32_t startPos = AParcel_getDataPosition(in);
        int32_t size = 0;
        binder_status_t rc = AParcel_readInt32(in, &size);
        if (rc != STATUS_OK || size < 4) return STATUS_BAD_VALUE;
        int32_t endPos = startPos + size;

        auto hasMore = [&]() { return AParcel_getDataPosition(in) < endPos; };
        if (hasMore()) { rc = AParcel_readInt64(in, &challenge); if (rc != STATUS_OK) return rc; }
        if (hasMore()) { rc = AParcel_readInt64(in, &userId); if (rc != STATUS_OK) return rc; }
        if (hasMore()) { rc = AParcel_readInt64(in, &authenticatorId); if (rc != STATUS_OK) return rc; }
        if (hasMore()) { rc = AParcel_readInt32(in, &authenticatorType); if (rc != STATUS_OK) return rc; }
        if (hasMore()) {
            int32_t tsNonNull = 0;
            rc = AParcel_readInt32(in, &tsNonNull);
            if (rc != STATUS_OK) return rc;
            if (tsNonNull) {
                int32_t tsStart = AParcel_getDataPosition(in);
                int32_t tsSize = 0;
                rc = AParcel_readInt32(in, &tsSize);
                if (rc != STATUS_OK || tsSize < 4) return STATUS_BAD_VALUE;
                if (AParcel_getDataPosition(in) < tsStart + tsSize)
                    AParcel_readInt64(in, &timestampMs);
                AParcel_setDataPosition(in, tsStart + tsSize);
            }
        }
        if (hasMore()) {
            AParcel_readByteArray(in, &mac, &HardwareAuthToken::readByteAlloc);
        }
        return AParcel_setDataPosition(in, endPos);
    }

    binder_status_t writeToParcel(AParcel* out) const {
        int32_t startPos = 0;
        binder_status_t rc = beginParcelable(out, &startPos);
        if (rc != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt64(out, challenge)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt64(out, userId)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt64(out, authenticatorId)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(out, authenticatorType)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(out, 1)) != STATUS_OK) return rc; // Timestamp non-null
        int32_t tsStart = 0;
        if ((rc = beginParcelable(out, &tsStart)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt64(out, timestampMs)) != STATUS_OK) return rc;
        if ((rc = endParcelable(out, tsStart)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeByteArray(out,
                reinterpret_cast<const int8_t*>(mac.data()),
                static_cast<int32_t>(mac.size()))) != STATUS_OK) return rc;
        return endParcelable(out, startPos);
    }
};

struct ComponentInfo {
    std::string componentId;
    std::string hardwareVersion;
    std::string firmwareVersion;
    std::string serialNumber;
    std::string softwareVersion;

    binder_status_t writeToParcel(AParcel* out) const {
        int32_t startPos = 0;
        binder_status_t rc = beginParcelable(out, &startPos);
        if (rc != STATUS_OK) return rc;
        if ((rc = writeString(out, componentId)) != STATUS_OK) return rc;
        if ((rc = writeString(out, hardwareVersion)) != STATUS_OK) return rc;
        if ((rc = writeString(out, firmwareVersion)) != STATUS_OK) return rc;
        if ((rc = writeString(out, serialNumber)) != STATUS_OK) return rc;
        if ((rc = writeString(out, softwareVersion)) != STATUS_OK) return rc;
        return endParcelable(out, startPos);
    }
};

struct CommonProps {
    int32_t sensorId = kSensorId;
    SensorStrength sensorStrength = SensorStrength::WEAK;
    int32_t maxEnrollmentsPerUser = 1;
    std::vector<ComponentInfo> componentInfo;

    static binder_status_t writeCompElem(AParcel* p, const void* arr, size_t idx) {
        const auto* v = static_cast<const std::vector<ComponentInfo>*>(arr);
        binder_status_t rc = AParcel_writeInt32(p, 1);
        if (rc != STATUS_OK) return rc;
        return (*v)[idx].writeToParcel(p);
    }

    binder_status_t writeToParcel(AParcel* out) const {
        int32_t startPos = 0;
        binder_status_t rc = beginParcelable(out, &startPos);
        if (rc != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(out, sensorId)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeByte(out, static_cast<int8_t>(sensorStrength))) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(out, maxEnrollmentsPerUser)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeParcelableArray(out, &componentInfo,
                static_cast<int32_t>(componentInfo.size()), &CommonProps::writeCompElem)) != STATUS_OK)
            return rc;
        return endParcelable(out, startPos);
    }
};

struct SensorProps {
    CommonProps commonProps;
    FaceSensorType sensorType = FaceSensorType::IR;
    bool halControlsPreview = true;
    int32_t previewDisplayId = 0;
    int32_t enrollPreviewWidth = 640;
    int32_t enrollPreviewHeight = 640;
    float enrollTranslationX = 0.0f;
    float enrollTranslationY = 0.0f;
    float enrollPreviewScale = 1.0f;
    bool supportsDetectInteraction = true;

    binder_status_t writeToParcel(AParcel* out) const {
        int32_t startPos = 0;
        binder_status_t rc = beginParcelable(out, &startPos);
        if (rc != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(out, 1)) != STATUS_OK) return rc;
        if ((rc = commonProps.writeToParcel(out)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeByte(out, static_cast<int8_t>(sensorType))) != STATUS_OK) return rc;
        if ((rc = AParcel_writeBool(out, halControlsPreview)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(out, previewDisplayId)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(out, enrollPreviewWidth)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(out, enrollPreviewHeight)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeFloat(out, enrollTranslationX)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeFloat(out, enrollTranslationY)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeFloat(out, enrollPreviewScale)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeBool(out, supportsDetectInteraction)) != STATUS_OK) return rc;
        return endParcelable(out, startPos);
    }
};

struct BaseFrame {
    AcquiredInfo acquiredInfo = AcquiredInfo::GOOD;
    int32_t vendorCode = 0;
    float pan = 0.0f;
    float tilt = 0.0f;
    float distance = 0.0f;
    bool isCancellable = false;

    binder_status_t writeToParcel(AParcel* out) const {
        int32_t startPos = 0;
        binder_status_t rc = beginParcelable(out, &startPos);
        if (rc != STATUS_OK) return rc;
        if ((rc = AParcel_writeByte(out, static_cast<int8_t>(acquiredInfo))) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(out, vendorCode)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeFloat(out, pan)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeFloat(out, tilt)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeFloat(out, distance)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeBool(out, isCancellable)) != STATUS_OK) return rc;
        return endParcelable(out, startPos);
    }
};

// =============================================================================
// ISessionCallback Client Wrapper
// =============================================================================
class SessionCallbackClient {
public:
    explicit SessionCallbackClient(AIBinder* binder) : binder_(binder) {
        if (binder_) {
            AIBinder_incStrong(binder_);
            if (!AIBinder_associateClass(binder_, g_clsSessionCallback)) {
                LOGW("Failed associating ISessionCallback class with remote binder");
            }
        }
    }
    ~SessionCallbackClient() {
        if (binder_) AIBinder_decStrong(binder_);
    }

    void onChallengeGenerated(int64_t challenge) {
        call(kCbOnChallengeGenerated, [&](AParcel* in) {
            return AParcel_writeInt64(in, challenge);
        });
    }
    void onChallengeRevoked(int64_t challenge) {
        call(kCbOnChallengeRevoked, [&](AParcel* in) {
            return AParcel_writeInt64(in, challenge);
        });
    }
    void onAuthenticationFrame(const BaseFrame& bf) {
        call(kCbOnAuthenticationFrame, [&](AParcel* in) {
            binder_status_t rc = AParcel_writeInt32(in, 1); // AuthenticationFrame non-null
            if (rc != STATUS_OK) return rc;
            int32_t afStart = 0;
            if ((rc = beginParcelable(in, &afStart)) != STATUS_OK) return rc;
            if ((rc = AParcel_writeInt32(in, 1)) != STATUS_OK) return rc; // BaseFrame non-null
            if ((rc = bf.writeToParcel(in)) != STATUS_OK) return rc;
            return endParcelable(in, afStart);
        });
    }
    void onEnrollmentFrame(EnrollmentStage stage, const BaseFrame& bf) {
        call(kCbOnEnrollmentFrame, [&](AParcel* in) {
            binder_status_t rc = AParcel_writeInt32(in, 1); // EnrollmentFrame non-null
            if (rc != STATUS_OK) return rc;
            int32_t efStart = 0;
            if ((rc = beginParcelable(in, &efStart)) != STATUS_OK) return rc;
            if ((rc = AParcel_writeInt32(in, 0)) != STATUS_OK) return rc; // @nullable Cell = null
            if ((rc = AParcel_writeByte(in, static_cast<int8_t>(stage))) != STATUS_OK) return rc;
            if ((rc = AParcel_writeInt32(in, 1)) != STATUS_OK) return rc; // BaseFrame non-null
            if ((rc = bf.writeToParcel(in)) != STATUS_OK) return rc;
            return endParcelable(in, efStart);
        });
    }
    void onError(FaceError err, int32_t vendorCode = 0) {
        call(kCbOnError, [&](AParcel* in) {
            binder_status_t rc = AParcel_writeByte(in, static_cast<int8_t>(err));
            if (rc != STATUS_OK) return rc;
            return AParcel_writeInt32(in, vendorCode);
        });
    }
    void onEnrollmentProgress(int32_t enrollmentId, int32_t remaining) {
        call(kCbOnEnrollmentProgress, [&](AParcel* in) {
            binder_status_t rc = AParcel_writeInt32(in, enrollmentId);
            if (rc != STATUS_OK) return rc;
            return AParcel_writeInt32(in, remaining);
        });
    }
    void onAuthenticationSucceeded(int32_t enrollmentId, const HardwareAuthToken& hat) {
        call(kCbOnAuthenticationSucceeded, [&](AParcel* in) {
            binder_status_t rc = AParcel_writeInt32(in, enrollmentId);
            if (rc != STATUS_OK) return rc;
            if ((rc = AParcel_writeInt32(in, 1)) != STATUS_OK) return rc;
            return hat.writeToParcel(in);
        });
    }
    void onAuthenticationFailed() {
        call(kCbOnAuthenticationFailed, [](AParcel*) { return STATUS_OK; });
    }
    void onLockoutTimed(int64_t durationMs) {
        call(kCbOnLockoutTimed, [&](AParcel* in) {
            return AParcel_writeInt64(in, durationMs);
        });
    }
    void onLockoutCleared() {
        call(kCbOnLockoutCleared, [](AParcel*) { return STATUS_OK; });
    }
    void onInteractionDetected() {
        call(kCbOnInteractionDetected, [](AParcel*) { return STATUS_OK; });
    }
    void onEnrollmentsEnumerated(const std::vector<int32_t>& ids) {
        call(kCbOnEnrollmentsEnumerated, [&](AParcel* in) {
            return AParcel_writeInt32Array(in, ids.data(), static_cast<int32_t>(ids.size()));
        });
    }
    void onFeaturesRetrieved(const std::vector<Feature>& features) {
        call(kCbOnFeaturesRetrieved, [&](AParcel* in) {
            std::vector<int8_t> raw;
            raw.reserve(features.size());
            for (auto f : features) raw.push_back(static_cast<int8_t>(f));
            return AParcel_writeByteArray(in, raw.data(), static_cast<int32_t>(raw.size()));
        });
    }
    void onFeatureSet(Feature f) {
        call(kCbOnFeatureSet, [&](AParcel* in) {
            return AParcel_writeByte(in, static_cast<int8_t>(f));
        });
    }
    void onEnrollmentsRemoved(const std::vector<int32_t>& ids) {
        call(kCbOnEnrollmentsRemoved, [&](AParcel* in) {
            return AParcel_writeInt32Array(in, ids.data(), static_cast<int32_t>(ids.size()));
        });
    }
    void onAuthenticatorIdRetrieved(int64_t id) {
        call(kCbOnAuthenticatorIdRetrieved, [&](AParcel* in) {
            return AParcel_writeInt64(in, id);
        });
    }
    void onAuthenticatorIdInvalidated(int64_t id) {
        call(kCbOnAuthenticatorIdInvalidated, [&](AParcel* in) {
            return AParcel_writeInt64(in, id);
        });
    }
    void onSessionClosed() {
        call(kCbOnSessionClosed, [](AParcel*) { return STATUS_OK; });
    }

private:
    void call(uint32_t tx, const std::function<binder_status_t(AParcel*)>& writeArgs) {
        if (!binder_) return;
        AParcel* in = nullptr;
        AParcel* out = nullptr;
        binder_status_t rc = AIBinder_prepareTransaction(binder_, &in);
        if (rc != STATUS_OK || !in) return;
        rc = writeArgs(in);
        if (rc == STATUS_OK) {
            rc = AIBinder_transact(binder_, tx, &in, &out, 0);
            if (rc != STATUS_OK) {
                LOGW("ISessionCallback tx=%u failed rc=%d", tx, rc);
            }
        }
        if (in) AParcel_delete(in);
        if (out) AParcel_delete(out);
    }

    AIBinder* binder_ = nullptr;
};

// =============================================================================
// Minimal Grayscale Baseline JPEG Encoder (for live IR preview via x13s_vcam)
// =============================================================================
static void writeIrPreviewJpeg(const uint8_t* gray, int srcW, int srcH) {
    int fd = open(kVcamFeedDev, O_WRONLY | O_NONBLOCK);
    if (fd < 0) return;
    // Downscale 2x (648x367 -> 640x360) into a tiny Y-only baseline JPEG?
    // Even simpler: write valid 640x480 monochrome JPEG (luminance-only SOI..EOI).
    // Wait: x13s_vcam accepts any valid baseline JPEG! Let's encode 320x240 grayscale.
    static constexpr int kW = 320, kH = 240;
    static const uint8_t kQuant[64] = {
        16,11,10,16,24,40,51,61, 12,12,14,19,26,58,60,55,
        14,13,16,24,40,57,69,56, 14,17,22,29,51,87,80,62,
        18,22,37,56,68,109,103,77, 24,35,55,64,81,104,113,92,
        49,64,78,87,103,121,120,101, 72,92,95,98,112,100,103,99
    };
    static const uint8_t kZig[64] = {
         0, 1, 8,16, 9, 2, 3,10, 17,24,32,25,18,11, 4, 5,
        12,19,26,33,40,48,41,34, 27,20,13, 6, 7,14,21,28,
        35,42,49,56,57,50,43,36, 29,22,15,23,30,37,44,51,
        58,59,52,45,38,31,39,46, 53,60,61,54,47,55,62,63
    };
    static const uint8_t kDcBits[16] = {0,1,5,1,1,1,1,1,1,0,0,0,0,0,0,0};
    static const uint8_t kDcVals[12] = {0,1,2,3,4,5,6,7,8,9,10,11};
    static const uint8_t kAcBits[16] = {0,2,1,3,3,2,4,3,5,5,4,4,0,0,1,125};
    static const uint8_t kAcVals[162] = {
        0x01,0x02,0x03,0x00,0x04,0x11,0x05,0x12,0x21,0x31,0x41,0x06,0x13,0x51,0x61,0x07,
        0x22,0x71,0x14,0x32,0x81,0x91,0xa1,0x08,0x23,0x42,0xb1,0xc1,0x15,0x52,0xd1,0xf0,
        0x24,0x33,0x62,0x72,0x82,0x09,0x0a,0x16,0x17,0x18,0x19,0x1a,0x25,0x26,0x27,0x28,
        0x29,0x2a,0x34,0x35,0x36,0x37,0x38,0x39,0x3a,0x43,0x44,0x45,0x46,0x47,0x48,0x49,
        0x4a,0x53,0x54,0x55,0x56,0x57,0x58,0x59,0x5a,0x63,0x64,0x65,0x66,0x67,0x68,0x69,
        0x6a,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x83,0x84,0x85,0x86,0x87,0x88,0x89,
        0x8a,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0xa2,0xa3,0xa4,0xa5,0xa6,0xa7,
        0xa8,0xa9,0xaa,0xb2,0xb3,0xb4,0xb5,0xb6,0xb7,0xb8,0xb9,0xba,0xc2,0xc3,0xc4,0xc5,
        0xc6,0xc7,0xc8,0xc9,0xca,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,0xe1,0xe2,
        0xe3,0xe4,0xe5,0xe6,0xe7,0xe8,0xe9,0xea,0xf1,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,
        0xf9,0xfa
    };

    static bool lutInit = false;
    static uint16_t dcCode[12]; static uint8_t dcLen[12];
    static uint16_t acCode[256]; static uint8_t acLen[256];
    static float cosT[8][8];
    if (!lutInit) {
        auto buildHuff = [](const uint8_t* bits, const uint8_t* vals, uint16_t* codes, uint8_t* lens) {
            uint16_t code = 0;
            int idx = 0;
            for (int len = 1; len <= 16; ++len) {
                for (int i = 0; i < bits[len - 1]; ++i) {
                    uint8_t s = vals[idx++];
                    codes[s] = code++;
                    lens[s] = static_cast<uint8_t>(len);
                }
                code <<= 1;
            }
        };
        buildHuff(kDcBits, kDcVals, dcCode, dcLen);
        buildHuff(kAcBits, kAcVals, acCode, acLen);
        for (int u = 0; u < 8; ++u)
            for (int x = 0; x < 8; ++x)
                cosT[u][x] = cosf((2 * x + 1) * u * 3.14159265f / 16.0f) * (u == 0 ? 0.35355339f : 0.5f);
        lutInit = true;
    }

    std::vector<uint8_t> out;
    out.reserve(32768);
    auto push = [&](uint8_t b) { out.push_back(b); };
    auto push16 = [&](uint16_t v) { out.push_back(v >> 8); out.push_back(v & 0xff); };

    // SOI + DQT + SOF0 (1 component grayscale) + DHT (DC/AC) + SOS
    push16(0xFFD8);
    push16(0xFFDB); push16(67); push(0);
    for (int i = 0; i < 64; ++i) push(kQuant[kZig[i]]);
    push16(0xFFC0); push16(11); push(8); push16(kH); push16(kW); push(1);
    push(1); push(0x11); push(0);
    push16(0xFFC4); push16(19 + 12); push(0x00);
    for (int i = 0; i < 16; ++i) push(kDcBits[i]);
    for (int i = 0; i < 12; ++i) push(kDcVals[i]);
    push16(0xFFC4); push16(19 + 162); push(0x10);
    for (int i = 0; i < 16; ++i) push(kAcBits[i]);
    for (int i = 0; i < 162; ++i) push(kAcVals[i]);
    push16(0xFFDA); push16(8); push(1); push(1); push(0x00); push(0); push(63); push(0);

    uint32_t bitBuf = 0;
    int bitCnt = 0;
    auto emitBits = [&](uint16_t bits, int n) {
        bitBuf = (bitBuf << n) | (bits & ((1u << n) - 1));
        bitCnt += n;
        while (bitCnt >= 8) {
            bitCnt -= 8;
            uint8_t b = static_cast<uint8_t>((bitBuf >> bitCnt) & 0xff);
            out.push_back(b);
            if (b == 0xFF) out.push_back(0x00);
        }
    };
    auto bitSize = [](int v) {
        int a = v < 0 ? -v : v;
        int n = 0;
        while (a > 0) { a >>= 1; ++n; }
        return n;
    };

    int prevDc = 0;
    for (int by = 0; by < kH; by += 8) {
        for (int bx = 0; bx < kW; bx += 8) {
            float tmp[8][8], blk[8][8];
            for (int y = 0; y < 8; ++y) {
                int sy = (by + y) * srcH / kH;
                for (int x = 0; x < 8; ++x) {
                    int sx = (bx + x) * srcW / kW;
                    blk[y][x] = static_cast<float>(gray[sy * srcW + sx]) - 128.0f;
                }
            }
            for (int y = 0; y < 8; ++y)
                for (int u = 0; u < 8; ++u) {
                    float s = 0;
                    for (int x = 0; x < 8; ++x) s += blk[y][x] * cosT[u][x];
                    tmp[y][u] = s;
                }
            int q[64];
            for (int v = 0; v < 8; ++v)
                for (int u = 0; u < 8; ++u) {
                    float s = 0;
                    for (int y = 0; y < 8; ++y) s += tmp[y][u] * cosT[v][y];
                    int idx = v * 8 + u;
                    q[idx] = static_cast<int>(std::round(s / kQuant[idx]));
                }
            int dc = q[0] - prevDc;
            prevDc = q[0];
            int dcs = bitSize(dc);
            emitBits(dcCode[dcs], dcLen[dcs]);
            if (dcs) emitBits(static_cast<uint16_t>(dc < 0 ? dc - 1 : dc), dcs);

            int zeros = 0;
            for (int i = 1; i < 64; ++i) {
                int val = q[kZig[i]];
                if (val == 0) {
                    ++zeros;
                } else {
                    while (zeros >= 16) { emitBits(acCode[0xF0], acLen[0xF0]); zeros -= 16; }
                    int s = bitSize(val);
                    uint8_t sym = static_cast<uint8_t>((zeros << 4) | s);
                    emitBits(acCode[sym], acLen[sym]);
                    emitBits(static_cast<uint16_t>(val < 0 ? val - 1 : val), s);
                    zeros = 0;
                }
            }
            if (zeros > 0) emitBits(acCode[0x00], acLen[0x00]);
        }
    }
    if (bitCnt > 0) emitBits(0xFF, 8 - bitCnt);
    push16(0xFFD9);

    (void)write(fd, out.data(), out.size());
    close(fd);
}

// =============================================================================
// ThinkPad X13s OV9734 IR Camera + PM8350C IR Flood Illuminator Pipeline
// =============================================================================
class IrCameraPipeline {
public:
    static constexpr uint32_t kW = 1296;
    static constexpr uint32_t kH = 734;

    ~IrCameraPipeline() { close(); }

    bool openSession(bool forEnrollPreview) {
        if (opened_) return true;
        // Signal x13s_cam_isp to yield msm_csiphy0 cleanly
        int fl = ::open(kIrActiveFlag, O_CREAT | O_WRONLY | O_CLOEXEC, 0644);
        if (fl >= 0) ::close(fl);
        irFlagOwned_ = true;
        if (forEnrollPreview) usleep(150000); // give x13s_cam_isp time to release csiphy0

        mediaFd_ = ::open("/dev/media0", O_RDWR | O_CLOEXEC);
        if (mediaFd_ < 0) {
            LOGE("open(/dev/media0) failed: %s", strerror(errno));
            close();
            return false;
        }

        if (!discoverAndLink()) {
            close();
            return false;
        }

        videoFd_ = ::open(vidDev_.c_str(), O_RDWR | O_NONBLOCK | O_CLOEXEC);
        if (videoFd_ < 0) {
            LOGE("open(%s) failed: %s", vidDev_.c_str(), strerror(errno));
            close();
            return false;
        }

        struct v4l2_format vf {};
        vf.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        vf.fmt.pix_mp.width = kW;
        vf.fmt.pix_mp.height = kH;
        vf.fmt.pix_mp.pixelformat = V4L2_PIX_FMT_SGRBG10P;
        vf.fmt.pix_mp.field = V4L2_FIELD_NONE;
        vf.fmt.pix_mp.num_planes = 1;
        if (xioctl(videoFd_, VIDIOC_S_FMT, &vf) < 0) {
            LOGE("VIDIOC_S_FMT failed: %s", strerror(errno));
            close();
            return false;
        }
        bytesPerLine_ = vf.fmt.pix_mp.plane_fmt[0].bytesperline;

        struct v4l2_requestbuffers rb {};
        rb.count = 4;
        rb.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        rb.memory = V4L2_MEMORY_MMAP;
        if (xioctl(videoFd_, VIDIOC_REQBUFS, &rb) < 0) {
            LOGE("VIDIOC_REQBUFS failed: %s", strerror(errno));
            close();
            return false;
        }

        bufs_.resize(rb.count);
        for (uint32_t i = 0; i < rb.count; ++i) {
            struct v4l2_plane pl {};
            struct v4l2_buffer b {};
            b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            b.memory = V4L2_MEMORY_MMAP;
            b.index = i;
            b.m.planes = &pl;
            b.length = 1;
            if (xioctl(videoFd_, VIDIOC_QUERYBUF, &b) < 0) { close(); return false; }
            bufs_[i].len = pl.length;
            bufs_[i].ptr = mmap(nullptr, pl.length, PROT_READ | PROT_WRITE, MAP_SHARED, videoFd_, pl.m.mem_offset);
            if (bufs_[i].ptr == MAP_FAILED) { close(); return false; }
            if (xioctl(videoFd_, VIDIOC_QBUF, &b) < 0) { close(); return false; }
        }

        enum v4l2_buf_type t = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
        if (xioctl(videoFd_, VIDIOC_STREAMON, &t) < 0) {
            LOGE("VIDIOC_STREAMON failed: %s", strerror(errno));
            close();
            return false;
        }
        streaming_ = true;
        opened_ = true;
        LOGI("OV9734 IR pipeline streaming (%ux%u via %s)", kW, kH, vidDev_.c_str());
        return true;
    }

    void setIrLed(bool on) {
        if (on) {
            // Clear strobe to 0 first so PM8350C resets its 1.28s hardware safety timer
            writeSysfs(std::string(kIrFlashDir) + "/flash_strobe", "0");
            writeSysfs(std::string(kIrFlashDir) + "/flash_timeout", "1280000");
            writeSysfs(std::string(kIrFlashDir) + "/flash_brightness", "500000");
            writeSysfs(std::string(kIrFlashDir) + "/flash_strobe", "1");
        } else {
            writeSysfs(std::string(kIrFlashDir) + "/flash_strobe", "0");
            writeSysfs(std::string(kIrFlashDir) + "/brightness", "0");
        }
    }

    bool grabFrame(std::vector<uint8_t>& outGray, double* outMean = nullptr, int skipFrames = 1) {
        if (!streaming_) return false;
        outGray.resize(kW * kH);
        for (int s = 0; s <= skipFrames; ++s) {
            struct pollfd pfd { videoFd_, POLLIN, 0 };
            int pr = poll(&pfd, 1, 1500);
            if (pr <= 0) return false;
            struct v4l2_plane pl {};
            struct v4l2_buffer b {};
            b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            b.memory = V4L2_MEMORY_MMAP;
            b.m.planes = &pl;
            b.length = 1;
            if (xioctl(videoFd_, VIDIOC_DQBUF, &b) < 0) return false;

            if (s == skipFrames) {
                const uint8_t* src = static_cast<const uint8_t*>(bufs_[b.index].ptr);
                uint32_t stride = bytesPerLine_ ? bytesPerLine_ : (pl.bytesused / kH);
                uint64_t sum = 0;
                for (uint32_t y = 0; y < kH; ++y) {
                    const uint8_t* row = src + y * stride;
                    uint8_t* dst = outGray.data() + y * kW;
                    for (uint32_t x = 0; x < kW; x += 4) {
                        uint32_t off = (x >> 2) * 5;
                        dst[x + 0] = row[off + 0];
                        dst[x + 1] = row[off + 1];
                        dst[x + 2] = row[off + 2];
                        dst[x + 3] = row[off + 3];
                        sum += row[off + 0] + row[off + 1] + row[off + 2] + row[off + 3];
                    }
                }
                if (outMean) *outMean = static_cast<double>(sum) / (kW * kH);
            }
            xioctl(videoFd_, VIDIOC_QBUF, &b);
        }
        return true;
    }

    void close() {
        setIrLed(false);
        if (streaming_ && videoFd_ >= 0) {
            enum v4l2_buf_type t = V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE;
            xioctl(videoFd_, VIDIOC_STREAMOFF, &t);
        }
        streaming_ = false;
        for (auto& b : bufs_) {
            if (b.ptr && b.ptr != MAP_FAILED) munmap(b.ptr, b.len);
        }
        bufs_.clear();
        if (videoFd_ >= 0) { ::close(videoFd_); videoFd_ = -1; }
        if (mediaFd_ >= 0) {
            // Restore ov5675 -> msm_csiphy0 so RGB webcam works normally
            if (ov9734Id_ && csiphyId_) setupLink(ov9734Id_, csiphyId_, false);
            if (ov5675Id_ && csiphyId_) setupLink(ov5675Id_, csiphyId_, true);
            ::close(mediaFd_);
            mediaFd_ = -1;
        }
        if (irFlagOwned_) {
            unlink(kIrActiveFlag);
            irFlagOwned_ = false;
        }
        opened_ = false;
    }

private:
    struct Ent {
        uint32_t id = 0, pads = 0, links = 0;
        std::string name, dev;
    };
    struct Buf { void* ptr = nullptr; size_t len = 0; };

    static int xioctl(int fd, unsigned long req, void* arg) {
        int r;
        do { r = ioctl(fd, req, arg); } while (r == -1 && errno == EINTR);
        return r;
    }

    static void writeSysfs(const std::string& path, const char* val) {
        int fd = ::open(path.c_str(), O_WRONLY | O_CLOEXEC);
        if (fd >= 0) {
            (void)write(fd, val, strlen(val));
            ::close(fd);
        }
    }

    static std::string resolveDev(uint32_t maj, uint32_t min) {
        DIR* d = opendir("/dev");
        if (!d) return "";
        struct dirent* de;
        while ((de = readdir(d))) {
            std::string p = std::string("/dev/") + de->d_name;
            struct stat st {};
            if (stat(p.c_str(), &st) == 0 && S_ISCHR(st.st_mode) &&
                major(st.st_rdev) == maj && minor(st.st_rdev) == min) {
                closedir(d);
                return p;
            }
        }
        closedir(d);
        return "";
    }

    bool setupLink(uint32_t srcId, uint32_t dstId, bool enable) {
        const Ent* src = nullptr;
        for (const auto& e : ents_) if (e.id == srcId) { src = &e; break; }
        if (!src || !src->links) return false;
        struct media_links_enum le {};
        le.entity = src->id;
        std::vector<media_pad_desc> pads(src->pads);
        std::vector<media_link_desc> links(src->links);
        le.pads = pads.data();
        le.links = links.data();
        if (xioctl(mediaFd_, MEDIA_IOC_ENUM_LINKS, &le) < 0) return false;
        for (auto& l : links) {
            if (l.sink.entity == dstId) {
                if (l.flags & MEDIA_LNK_FL_IMMUTABLE) return true;
                l.flags = enable ? MEDIA_LNK_FL_ENABLED : 0;
                return xioctl(mediaFd_, MEDIA_IOC_SETUP_LINK, &l) == 0;
            }
        }
        return false;
    }

    static bool setSubdevFmt(const std::string& dev, uint32_t pad) {
        int fd = ::open(dev.c_str(), O_RDWR | O_CLOEXEC);
        if (fd < 0) return false;
        struct v4l2_subdev_format fmt {};
        fmt.which = V4L2_SUBDEV_FORMAT_ACTIVE;
        fmt.pad = pad;
        fmt.format.width = kW;
        fmt.format.height = kH;
        fmt.format.code = MEDIA_BUS_FMT_SGRBG10_1X10;
        fmt.format.field = V4L2_FIELD_NONE;
        int r = xioctl(fd, VIDIOC_SUBDEV_S_FMT, &fmt);
        ::close(fd);
        return r == 0;
    }

    bool discoverAndLink() {
        ents_.clear();
        struct media_entity_desc ed {};
        ed.id = MEDIA_ENT_ID_FLAG_NEXT;
        while (xioctl(mediaFd_, MEDIA_IOC_ENUM_ENTITIES, &ed) == 0) {
            Ent e;
            e.id = ed.id; e.name = ed.name; e.pads = ed.pads; e.links = ed.links;
            if (ed.dev.major) e.dev = resolveDev(ed.dev.major, ed.dev.minor);
            ents_.push_back(e);
            ed.id |= MEDIA_ENT_ID_FLAG_NEXT;
        }
        auto findSub = [&](const char* s) -> const Ent* {
            for (const auto& e : ents_)
                if (e.name.find(s) != std::string::npos) return &e;
            return nullptr;
        };
        const Ent* ov9734 = findSub("ov9734");
        const Ent* ov5675 = findSub("ov5675");
        const Ent* csiphy = findSub("msm_csiphy0");
        const Ent* csid   = findSub("msm_csid4");
        const Ent* vfe    = findSub("msm_vfe4_rdi0");
        const Ent* vid    = findSub("msm_vfe4_video0");
        if (!ov9734 || !csiphy || !csid || !vfe || !vid) {
            LOGE("Missing IR camss entities (ov9734=%p csiphy=%p csid=%p vfe=%p vid=%p)",
                 ov9734, csiphy, csid, vfe, vid);
            return false;
        }
        ov9734Id_ = ov9734->id;
        ov5675Id_ = ov5675 ? ov5675->id : 0;
        csiphyId_ = csiphy->id;
        vidDev_ = vid->dev;

        // Disable all mutable enabled links first
        for (const auto& e : ents_) {
            if (!e.links) continue;
            struct media_links_enum le {};
            le.entity = e.id;
            std::vector<media_pad_desc> pads(e.pads);
            std::vector<media_link_desc> links(e.links);
            le.pads = pads.data();
            le.links = links.data();
            if (xioctl(mediaFd_, MEDIA_IOC_ENUM_LINKS, &le) == 0) {
                for (auto& l : links) {
                    if ((l.flags & MEDIA_LNK_FL_ENABLED) && !(l.flags & MEDIA_LNK_FL_IMMUTABLE)) {
                        l.flags &= ~MEDIA_LNK_FL_ENABLED;
                        xioctl(mediaFd_, MEDIA_IOC_SETUP_LINK, &l);
                    }
                }
            }
        }

        if (!setupLink(ov9734->id, csiphy->id, true) ||
            !setupLink(csiphy->id, csid->id, true) ||
            !setupLink(csid->id, vfe->id, true) ||
            !setupLink(vfe->id, vid->id, true)) {
            LOGE("Failed linking OV9734 -> csiphy0 -> csid4 -> vfe4_rdi0");
            return false;
        }

        return setSubdevFmt(ov9734->dev, 0) &&
               setSubdevFmt(csiphy->dev, 0) && setSubdevFmt(csiphy->dev, 1) &&
               setSubdevFmt(csid->dev, 0)   && setSubdevFmt(csid->dev, 1) &&
               setSubdevFmt(vfe->dev, 0)    && setSubdevFmt(vfe->dev, 1);
    }

    bool opened_ = false;
    bool streaming_ = false;
    bool irFlagOwned_ = false;
    int mediaFd_ = -1;
    int videoFd_ = -1;
    uint32_t bytesPerLine_ = 0;
    uint32_t ov9734Id_ = 0, ov5675Id_ = 0, csiphyId_ = 0;
    std::string vidDev_;
    std::vector<Ent> ents_;
    std::vector<Buf> bufs_;
};

// =============================================================================
// On-Device Face Detection (YuNet) + Alignment + Embedding (SFace) via ORT
// =============================================================================
struct DetectedFace {
    float x = 0, y = 0, w = 0, h = 0;
    float score = 0;
    float lm[5][2] = {}; // right eye, left eye, nose, right mouth, left mouth
};

class FaceMlEngine {
public:
    static constexpr int kDetW = 640;
    static constexpr int kDetH = 640;
    static constexpr int kEmbDim = 128;

    bool init() {
        std::lock_guard<std::mutex> lk(mu_);
        if (ready_) return true;

        const char* ortPath = (access(kOrtLibPath, R_OK) == 0) ? kOrtLibPath : kOrtLibFallback;
        const char* yunetPath = (access(kYunetPath, R_OK) == 0) ? kYunetPath : kYunetFallback;
        const char* sfacePath = (access(kSfacePath, R_OK) == 0) ? kSfacePath : kSfaceFallback;

        void* h = dlopen(ortPath, RTLD_NOW);
        if (!h) {
            LOGE("dlopen(%s) failed: %s", ortPath, dlerror());
            return false;
        }
        using FnGetApiBase = const OrtApiBase* (*)();
        auto fn = reinterpret_cast<FnGetApiBase>(dlsym(h, "OrtGetApiBase"));
        if (!fn) { LOGE("OrtGetApiBase missing"); return false; }
        api_ = fn()->GetApi(ORT_API_VERSION);
        if (!api_) { LOGE("ORT GetApi(%d) returned null", ORT_API_VERSION); return false; }

        if (!check(api_->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "x13s_face", &env_))) return false;
        if (!check(api_->CreateSessionOptions(&opts_))) return false;
        (void)api_->SetIntraOpNumThreads(opts_, 4);
        (void)api_->SetSessionGraphOptimizationLevel(opts_, ORT_ENABLE_BASIC);
        if (!check(api_->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &memInfo_))) return false;

        if (!check(api_->CreateSession(env_, yunetPath, opts_, &yunet_))) {
            LOGE("Failed loading YuNet model: %s", yunetPath);
            return false;
        }
        if (!check(api_->CreateSession(env_, sfacePath, opts_, &sface_))) {
            LOGE("Failed loading SFace model: %s", sfacePath);
            return false;
        }

        // Resolve SFace input/output names dynamically
        OrtAllocator* alloc = nullptr;
        if (check(api_->GetAllocatorWithDefaultOptions(&alloc))) {
            char* inName = nullptr;
            char* outName = nullptr;
            if (check(api_->SessionGetInputName(sface_, 0, alloc, &inName)) && inName) {
                sfaceInName_ = inName;
                (void)api_->AllocatorFree(alloc, inName);
            }
            if (check(api_->SessionGetOutputName(sface_, 0, alloc, &outName)) && outName) {
                sfaceOutName_ = outName;
                (void)api_->AllocatorFree(alloc, outName);
            }
        }
        if (sfaceInName_.empty()) sfaceInName_ = "data";
        if (sfaceOutName_.empty()) sfaceOutName_ = "fc1";

        ready_ = true;
        LOGI("ONNX FaceMlEngine ready (YuNet + SFace in=%s out=%s)",
             sfaceInName_.c_str(), sfaceOutName_.c_str());
        return true;
    }

    // Contrast-stretch raw IR grayscale to full 0..255 dynamic range for ML robustness
    static void normalizeIr(const std::vector<uint8_t>& raw, std::vector<uint8_t>& norm) {
        norm.resize(raw.size());
        uint32_t hist[256] = {};
        for (size_t i = 0; i < raw.size(); i += 4) hist[raw[i]]++;
        uint32_t total = static_cast<uint32_t>(raw.size() / 4);
        uint32_t loCnt = total / 100;       // 1st percentile
        uint32_t hiCnt = total * 99 / 100;  // 99th percentile
        uint32_t acc = 0;
        int lo = 0, hi = 255;
        for (int i = 0; i < 256; ++i) {
            acc += hist[i];
            if (acc >= loCnt) { lo = i; break; }
        }
        acc = 0;
        for (int i = 0; i < 256; ++i) {
            acc += hist[i];
            if (acc >= hiCnt) { hi = i; break; }
        }
        float scale = (hi > lo + 8) ? (255.0f / static_cast<float>(hi - lo)) : 1.0f;
        for (size_t i = 0; i < raw.size(); ++i) {
            float v = (static_cast<float>(raw[i]) - lo) * scale;
            norm[i] = static_cast<uint8_t>(std::clamp(v, 0.0f, 255.0f));
        }
    }

    bool detectLargestFace(const std::vector<uint8_t>& gray, int srcW, int srcH, DetectedFace& best) {
        std::lock_guard<std::mutex> lk(mu_);
        if (!ready_) return false;

        // Prepare NCHW [1, 3, 640, 640] float tensor with aspect-preserving letterboxing
        float scale = std::min(static_cast<float>(kDetW) / srcW, static_cast<float>(kDetH) / srcH);
        int scaledW = std::max(1, static_cast<int>(srcW * scale));
        int scaledH = std::max(1, static_cast<int>(srcH * scale));
        int padX = (kDetW - scaledW) / 2;
        int padY = (kDetH - scaledH) / 2;

        std::vector<float> inp(3 * kDetH * kDetW, 0.0f);
        for (int y = 0; y < scaledH; ++y) {
            int sy = std::min(srcH - 1, static_cast<int>(y / scale));
            int dy = y + padY;
            for (int x = 0; x < scaledW; ++x) {
                int sx = std::min(srcW - 1, static_cast<int>(x / scale));
                int dx = x + padX;
                float v = static_cast<float>(gray[sy * srcW + sx]);
                int idx = dy * kDetW + dx;
                inp[0 * kDetH * kDetW + idx] = v;
                inp[1 * kDetH * kDetW + idx] = v;
                inp[2 * kDetH * kDetW + idx] = v;
            }
        }

        int64_t shape[4] = {1, 3, kDetH, kDetW};
        OrtValue* inTensor = nullptr;
        if (!check(api_->CreateTensorWithDataAsOrtValue(
                memInfo_, inp.data(), inp.size() * sizeof(float),
                shape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &inTensor))) {
            return false;
        }

        const char* inNames[] = {"input"};
        const char* outNames[] = {
            "cls_8", "cls_16", "cls_32",
            "obj_8", "obj_16", "obj_32",
            "bbox_8", "bbox_16", "bbox_32",
            "kps_8", "kps_16", "kps_32"
        };
        OrtValue* outs[12] = {};
        bool ok = check(api_->Run(yunet_, nullptr, inNames, &inTensor, 1, outNames, 12, outs));
        api_->ReleaseValue(inTensor);
        if (!ok) return false;

        const int strides[3] = {8, 16, 32};
        float invScale = 1.0f / scale;

        bool found = false;
        float bestAreaScore = 0.0f;
        for (int s = 0; s < 3; ++s) {
            int stride = strides[s];
            int cols = kDetW / stride;
            int rows = kDetH / stride;
            float* cls = nullptr;
            float* obj = nullptr;
            float* bbox = nullptr;
            float* kps = nullptr;
            if (!check(api_->GetTensorMutableData(outs[s], reinterpret_cast<void**>(&cls))) ||
                !check(api_->GetTensorMutableData(outs[3 + s], reinterpret_cast<void**>(&obj))) ||
                !check(api_->GetTensorMutableData(outs[6 + s], reinterpret_cast<void**>(&bbox))) ||
                !check(api_->GetTensorMutableData(outs[9 + s], reinterpret_cast<void**>(&kps)))) {
                continue;
            }

            for (int r = 0; r < rows; ++r) {
                for (int c = 0; c < cols; ++c) {
                    int idx = r * cols + c;
                    float cs = std::clamp(cls[idx], 0.0f, 1.0f);
                    float os = std::clamp(obj[idx], 0.0f, 1.0f);
                    float score = std::sqrt(cs * os);
                    if (score < 0.55f) continue;

                    float cx = (c + bbox[idx * 4 + 0]) * stride;
                    float cy = (r + bbox[idx * 4 + 1]) * stride;
                    float bw = std::exp(bbox[idx * 4 + 2]) * stride;
                    float bh = std::exp(bbox[idx * 4 + 3]) * stride;
                    float areaScore = bw * bh * score;
                    if (areaScore > bestAreaScore) {
                        bestAreaScore = areaScore;
                        found = true;
                        best.x = (cx - bw * 0.5f - padX) * invScale;
                        best.y = (cy - bh * 0.5f - padY) * invScale;
                        best.w = bw * invScale;
                        best.h = bh * invScale;
                        best.score = score;
                        for (int k = 0; k < 5; ++k) {
                            best.lm[k][0] = ((c + kps[idx * 10 + k * 2 + 0]) * stride - padX) * invScale;
                            best.lm[k][1] = ((r + kps[idx * 10 + k * 2 + 1]) * stride - padY) * invScale;
                        }
                    }
                }
            }
        }
        for (auto* o : outs) if (o) api_->ReleaseValue(o);
        return found;
    }

    bool extractEmbedding(const std::vector<uint8_t>& gray, int srcW, int srcH,
                          const DetectedFace& face, std::array<float, kEmbDim>& emb) {
        std::lock_guard<std::mutex> lk(mu_);
        if (!ready_) return false;

        // Standard 112x112 ArcFace/SFace 5-point reference landmarks
        static constexpr float kRef[5][2] = {
            {38.2946f, 51.6963f},
            {73.5318f, 51.5014f},
            {56.0252f, 71.7366f},
            {41.5493f, 92.3655f},
            {70.7299f, 92.2041f},
        };

        // Compute 2D similarity transform mapping kRef -> face.lm (dst->src for bilinear warp)
        float mxD = 0, myD = 0, mxS = 0, myS = 0;
        for (int i = 0; i < 5; ++i) {
            mxD += kRef[i][0]; myD += kRef[i][1];
            mxS += face.lm[i][0]; myS += face.lm[i][1];
        }
        mxD *= 0.2f; myD *= 0.2f; mxS *= 0.2f; myS *= 0.2f;

        float denom = 0, aNum = 0, bNum = 0;
        for (int i = 0; i < 5; ++i) {
            float dx = kRef[i][0] - mxD, dy = kRef[i][1] - myD;
            float sx = face.lm[i][0] - mxS, sy = face.lm[i][1] - myS;
            denom += dx * dx + dy * dy;
            aNum += dx * sx + dy * sy;
            bNum += dx * sy - dy * sx;
        }
        if (denom < 1e-4f) return false;
        float a = aNum / denom;
        float b = bNum / denom;
        float tx = mxS - (a * mxD - b * myD);
        float ty = myS - (b * mxD + a * myD);

        // Warp aligned 112x112 crop into NCHW [1, 3, 112, 112] float tensor
        std::vector<float> inp(3 * 112 * 112);
        for (int y = 0; y < 112; ++y) {
            for (int x = 0; x < 112; ++x) {
                float sx = a * x - b * y + tx;
                float sy = b * x + a * y + ty;
                float val = 0.0f;
                int x0 = static_cast<int>(std::floor(sx));
                int y0 = static_cast<int>(std::floor(sy));
                if (x0 >= 0 && y0 >= 0 && x0 + 1 < srcW && y0 + 1 < srcH) {
                    float fx = sx - x0, fy = sy - y0;
                    float v00 = gray[y0 * srcW + x0];
                    float v10 = gray[y0 * srcW + x0 + 1];
                    float v01 = gray[(y0 + 1) * srcW + x0];
                    float v11 = gray[(y0 + 1) * srcW + x0 + 1];
                    val = (1 - fy) * ((1 - fx) * v00 + fx * v10) +
                          fy * ((1 - fx) * v01 + fx * v11);
                }
                int idx = y * 112 + x;
                inp[0 * 112 * 112 + idx] = val;
                inp[1 * 112 * 112 + idx] = val;
                inp[2 * 112 * 112 + idx] = val;
            }
        }

        int64_t shape[4] = {1, 3, 112, 112};
        OrtValue* inTensor = nullptr;
        if (!check(api_->CreateTensorWithDataAsOrtValue(
                memInfo_, inp.data(), inp.size() * sizeof(float),
                shape, 4, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &inTensor))) {
            return false;
        }
        const char* inNames[] = {sfaceInName_.c_str()};
        const char* outNames[] = {sfaceOutName_.c_str()};
        OrtValue* outTensor = nullptr;
        bool ok = check(api_->Run(sface_, nullptr, inNames, &inTensor, 1, outNames, 1, &outTensor));
        api_->ReleaseValue(inTensor);
        if (!ok || !outTensor) return false;

        float* outData = nullptr;
        if (!check(api_->GetTensorMutableData(outTensor, reinterpret_cast<void**>(&outData))) || !outData) {
            api_->ReleaseValue(outTensor);
            return false;
        }
        double normSq = 0.0;
        for (int i = 0; i < kEmbDim; ++i) {
            emb[i] = outData[i];
            normSq += static_cast<double>(emb[i]) * emb[i];
        }
        api_->ReleaseValue(outTensor);
        float invNorm = normSq > 1e-12 ? static_cast<float>(1.0 / std::sqrt(normSq)) : 0.0f;
        for (int i = 0; i < kEmbDim; ++i) emb[i] *= invNorm;
        return invNorm > 0.0f;
    }

    static float cosineSim(const std::array<float, kEmbDim>& a, const std::array<float, kEmbDim>& b) {
        double s = 0.0;
        for (int i = 0; i < kEmbDim; ++i) s += static_cast<double>(a[i]) * b[i];
        return static_cast<float>(s);
    }

private:
    bool check(OrtStatus* st) {
        if (!st) return true;
        LOGE("ORT error: %s", api_->GetErrorMessage(st));
        api_->ReleaseStatus(st);
        return false;
    }

    std::mutex mu_;
    bool ready_ = false;
    const OrtApi* api_ = nullptr;
    OrtEnv* env_ = nullptr;
    OrtSessionOptions* opts_ = nullptr;
    OrtMemoryInfo* memInfo_ = nullptr;
    OrtSession* yunet_ = nullptr;
    OrtSession* sface_ = nullptr;
    std::string sfaceInName_;
    std::string sfaceOutName_;
};

FaceMlEngine g_ml;

// =============================================================================
// Per-User Face Template Storage (/data/vendor/face/)
// =============================================================================
struct FaceTemplate {
    uint32_t magic = 0x58314643; // "X1FC"
    int32_t userId = 0;
    int32_t enrollmentId = 0;
    int64_t authenticatorId = 0;
    uint32_t numSamples = 0;
    std::array<std::array<float, FaceMlEngine::kEmbDim>, 5> embeddings{};
};

class TemplateStore {
public:
    static void ensureDir() {
        mkdir("/data/vendor", 0770);
        mkdir(kTemplateDir, 0700);
    }

    static std::string pathFor(int32_t userId, int32_t enrollmentId) {
        char buf[128];
        snprintf(buf, sizeof(buf), "%s/u%d_e%d.bin", kTemplateDir, userId, enrollmentId);
        return buf;
    }

    static bool save(const FaceTemplate& tpl) {
        ensureDir();
        std::ofstream f(pathFor(tpl.userId, tpl.enrollmentId), std::ios::binary | std::ios::trunc);
        if (!f) return false;
        f.write(reinterpret_cast<const char*>(&tpl), sizeof(tpl));
        return f.good();
    }

    static std::vector<FaceTemplate> loadForUser(int32_t userId) {
        std::vector<FaceTemplate> out;
        DIR* d = opendir(kTemplateDir);
        if (!d) return out;
        char prefix[32];
        snprintf(prefix, sizeof(prefix), "u%d_e", userId);
        size_t plen = strlen(prefix);
        struct dirent* de;
        while ((de = readdir(d))) {
            if (strncmp(de->d_name, prefix, plen) == 0) {
                std::string p = std::string(kTemplateDir) + "/" + de->d_name;
                std::ifstream f(p, std::ios::binary);
                FaceTemplate tpl {};
                if (f.read(reinterpret_cast<char*>(&tpl), sizeof(tpl)) &&
                    tpl.magic == 0x58314643 && tpl.userId == userId &&
                    tpl.numSamples > 0 && tpl.numSamples <= 5) {
                    out.push_back(tpl);
                }
            }
        }
        closedir(d);
        return out;
    }

    static std::vector<int32_t> removeIds(int32_t userId, const std::vector<int32_t>& ids) {
        std::vector<int32_t> removed;
        for (int32_t id : ids) {
            if (unlink(pathFor(userId, id).c_str()) == 0) {
                removed.push_back(id);
            }
        }
        return removed;
    }
};

// =============================================================================
// Face Session Implementation
// =============================================================================
class FaceSession;

struct CancelHandle {
    std::weak_ptr<FaceSession> session;
    uint64_t opId = 0;
};

class FaceSession : public std::enable_shared_from_this<FaceSession> {
public:
    FaceSession(int32_t /*sensorId*/, int32_t userId, AIBinder* cbBinder)
        : userId_(userId), cb_(cbBinder) {
        worker_ = std::thread([this]() { workerLoop(); });
    }

    ~FaceSession() {
        shutdown();
    }

    void shutdown() {
        {
            std::lock_guard<std::mutex> lk(mu_);
            if (closing_) return;
            closing_ = true;
            cancelFlag_.store(true);
        }
        cv_.notify_all();
        if (worker_.joinable()) worker_.join();
    }

    void cancelOp(uint64_t opId) {
        std::lock_guard<std::mutex> lk(mu_);
        if (currentOpId_ == opId) {
            cancelFlag_.store(true);
        }
    }

    uint64_t enqueue(std::function<void(uint64_t)> fn) {
        std::lock_guard<std::mutex> lk(mu_);
        uint64_t id = ++nextOpId_;
        queue_.push({id, std::move(fn)});
        cv_.notify_one();
        return id;
    }

    SessionCallbackClient& cb() { return cb_; }
    int32_t userId() const { return userId_; }

    // Operations run sequentially on worker_
    void doGenerateChallenge() {
        int64_t ch = randomNonZeroInt64();
        challenge_ = ch;
        cb_.onChallengeGenerated(ch);
    }

    void doRevokeChallenge(int64_t ch) {
        if (challenge_ == ch) challenge_ = 0;
        cb_.onChallengeRevoked(ch);
    }

    void doEnumerate() {
        auto tpls = TemplateStore::loadForUser(userId_);
        std::vector<int32_t> ids;
        for (const auto& t : tpls) ids.push_back(t.enrollmentId);
        cb_.onEnrollmentsEnumerated(ids);
    }

    void doRemove(const std::vector<int32_t>& ids) {
        auto removed = TemplateStore::removeIds(userId_, ids);
        cb_.onEnrollmentsRemoved(removed);
    }

    void doGetFeatures() {
        std::vector<Feature> fs;
        if (requireAttention_) fs.push_back(Feature::REQUIRE_ATTENTION);
        cb_.onFeaturesRetrieved(fs);
    }

    void doSetFeature(Feature f, bool enabled) {
        if (f == Feature::REQUIRE_ATTENTION) requireAttention_ = enabled;
        cb_.onFeatureSet(f);
    }

    void doGetAuthenticatorId() {
        auto tpls = TemplateStore::loadForUser(userId_);
        int64_t aid = tpls.empty() ? 0 : tpls[0].authenticatorId;
        cb_.onAuthenticatorIdRetrieved(aid);
    }

    void doInvalidateAuthenticatorId() {
        auto tpls = TemplateStore::loadForUser(userId_);
        int64_t aid = randomNonZeroInt64();
        for (auto& t : tpls) {
            t.authenticatorId = aid;
            TemplateStore::save(t);
        }
        cb_.onAuthenticatorIdInvalidated(aid);
    }

    void doResetLockout() {
        failedAttempts_ = 0;
        lockoutUntilMs_ = 0;
        cb_.onLockoutCleared();
    }

    void doClose() {
        cb_.onSessionClosed();
    }

    static double faceRegionMean(const std::vector<uint8_t>& img, int w, int h, const DetectedFace& f) {
        int x0 = std::clamp(static_cast<int>(f.x + f.w * 0.2f), 0, w - 1);
        int y0 = std::clamp(static_cast<int>(f.y + f.h * 0.2f), 0, h - 1);
        int x1 = std::clamp(static_cast<int>(f.x + f.w * 0.8f), x0 + 1, w);
        int y1 = std::clamp(static_cast<int>(f.y + f.h * 0.8f), y0 + 1, h);
        uint64_t sum = 0;
        uint64_t cnt = 0;
        for (int y = y0; y < y1; y += 2) {
            for (int x = x0; x < x1; x += 2) {
                sum += img[y * w + x];
                ++cnt;
            }
        }
        return cnt ? static_cast<double>(sum) / cnt : 0.0;
    }

    static void renderPreviewFrame(ANativeWindow* win, const uint8_t* gray, int srcW, int srcH) {
        if (!win || !gray) return;
        constexpr int kOut = 640;
        ANativeWindow_Buffer buf {};
        if (ANativeWindow_lock(win, &buf, nullptr) != 0) return;
        if (buf.bits && buf.width > 0 && buf.height > 0) {
            int crop = std::min(srcW, srcH);
            int offX = (srcW - crop) / 2;
            int offY = (srcH - crop) / 2;
            int dstW = std::min(buf.width, kOut);
            int dstH = std::min(buf.height, kOut);
            auto* dstBase = static_cast<uint32_t*>(buf.bits);
            for (int y = 0; y < dstH; ++y) {
                int sy = offY + (y * crop) / dstH;
                uint32_t* dstRow = dstBase + static_cast<size_t>(y) * buf.stride;
                const uint8_t* srcRow = gray + static_cast<size_t>(sy) * srcW;
                for (int x = 0; x < dstW; ++x) {
                    // Mirror horizontally like a selfie preview
                    int sx = offX + ((dstW - 1 - x) * crop) / dstW;
                    uint8_t v = srcRow[sx];
                    dstRow[x] = 0xFF000000u | (static_cast<uint32_t>(v) << 16) |
                                (static_cast<uint32_t>(v) << 8) | static_cast<uint32_t>(v);
                }
            }
        }
        ANativeWindow_unlockAndPost(win);
    }

    void doEnroll(uint64_t opId, ANativeWindow* previewWin = nullptr) {
        struct WinGuard {
            ANativeWindow* w;
            ~WinGuard() { if (w) ANativeWindow_release(w); }
        } winGuard { previewWin };

        if (previewWin) {
            ANativeWindow_setBuffersGeometry(previewWin, 640, 640, WINDOW_FORMAT_RGBA_8888);
            LOGI("IR Face enrollment preview Surface attached (640x640 RGBA)");
        }

        LOGI("Starting IR Face enrollment for user %d", userId_);
        if (!g_ml.init()) {
            cb_.onError(FaceError::HW_UNAVAILABLE);
            return;
        }
        IrCameraPipeline cam;
        if (!cam.openSession(true)) {
            cb_.onError(FaceError::HW_UNAVAILABLE);
            return;
        }

        FaceTemplate tpl {};
        tpl.userId = userId_;
        tpl.enrollmentId = 1;
        tpl.authenticatorId = randomNonZeroInt64();
        tpl.numSamples = 0;

        constexpr int kTargetSamples = 5;
        std::vector<uint8_t> rawOff, rawOn, normOn;
        int64_t deadline = boottimeMs() + 30000;
        bool sentFirstFrame = false;

        // Grab clean LED-OFF baseline before strobing the IR flood illuminator
        cam.setIrLed(false);
        (void)cam.grabFrame(rawOff, nullptr, 1);

        // Turn IR flood LED ON and flush all 4 V4L2 ring-buffer frames so every
        // subsequent frame is guaranteed freshly illuminated.
        cam.setIrLed(true);
        int64_t lastLedRefreshMs = boottimeMs();
        (void)cam.grabFrame(rawOn, nullptr, 4);

        int64_t lastSampleMs = 0;
        while (tpl.numSamples < kTargetSamples && boottimeMs() < deadline) {
            if (cancelFlag_.load()) {
                cam.setIrLed(false);
                cb_.onError(FaceError::CANCELED);
                return;
            }

            // Refresh PM8350C 1.28s flash strobe every 750ms to keep IR illumination continuous
            int64_t nowMs = boottimeMs();
            if (nowMs - lastLedRefreshMs >= 750) {
                cam.setIrLed(true);
                lastLedRefreshMs = nowMs;
            }

            if (!cam.grabFrame(rawOn, nullptr, 0)) continue;

            FaceMlEngine::normalizeIr(rawOn, normOn);
            renderPreviewFrame(previewWin, normOn.data(), IrCameraPipeline::kW, IrCameraPipeline::kH);
            writeIrPreviewJpeg(normOn.data(), IrCameraPipeline::kW, IrCameraPipeline::kH);

            if (!sentFirstFrame) {
                BaseFrame bf {};
                bf.acquiredInfo = AcquiredInfo::FIRST_FRAME_RECEIVED;
                cb_.onEnrollmentFrame(EnrollmentStage::FIRST_FRAME_RECEIVED, bf);
                sentFirstFrame = true;
            }

            DetectedFace face {};
            if (!g_ml.detectLargestFace(normOn, IrCameraPipeline::kW, IrCameraPipeline::kH, face)) {
                BaseFrame bf {};
                bf.acquiredInfo = AcquiredInfo::NOT_DETECTED;
                cb_.onEnrollmentFrame(EnrollmentStage::WAITING_FOR_CENTERING, bf);
                continue;
            }

            // Check face size & IR reflectance
            if (face.w < 110.0f) {
                BaseFrame bf {};
                bf.acquiredInfo = AcquiredInfo::TOO_FAR;
                cb_.onEnrollmentFrame(EnrollmentStage::WAITING_FOR_CENTERING, bf);
                continue;
            }
            if (face.w > 650.0f) {
                BaseFrame bf {};
                bf.acquiredInfo = AcquiredInfo::TOO_CLOSE;
                cb_.onEnrollmentFrame(EnrollmentStage::WAITING_FOR_CENTERING, bf);
                continue;
            }

            double delta = faceRegionMean(rawOn, IrCameraPipeline::kW, IrCameraPipeline::kH, face) -
                           faceRegionMean(rawOff, IrCameraPipeline::kW, IrCameraPipeline::kH, face);
            if (delta < 3.0) {
                LOGW("Enroll IR reflectance too low (delta=%.2f); retrying", delta);
                BaseFrame bf {};
                bf.acquiredInfo = AcquiredInfo::INSUFFICIENT;
                cb_.onEnrollmentFrame(EnrollmentStage::WAITING_FOR_CENTERING, bf);
                continue;
            }

            // Space accepted samples by 450ms while keeping live preview smooth
            if (lastSampleMs != 0 && (boottimeMs() - lastSampleMs) < 450) {
                continue;
            }

            std::array<float, FaceMlEngine::kEmbDim> emb {};
            if (!g_ml.extractEmbedding(normOn, IrCameraPipeline::kW, IrCameraPipeline::kH, face, emb)) {
                continue;
            }

            tpl.embeddings[tpl.numSamples++] = emb;
            lastSampleMs = boottimeMs();
            int remaining = kTargetSamples - static_cast<int>(tpl.numSamples);
            if (remaining == 0) {
                if (!TemplateStore::save(tpl)) {
                    LOGE("Failed saving face template for user %d", userId_);
                    cam.setIrLed(false);
                    cb_.onError(FaceError::UNABLE_TO_PROCESS);
                    return;
                }
            }
            BaseFrame bf {};
            bf.acquiredInfo = AcquiredInfo::GOOD;
            EnrollmentStage st = remaining == 0 ? EnrollmentStage::ENROLLMENT_FINISHED
                                                : EnrollmentStage::HOLD_STILL_IN_CENTER;
            cb_.onEnrollmentFrame(st, bf);
            cb_.onEnrollmentProgress(tpl.enrollmentId, remaining);
            LOGI("Enrolled IR sample %u/%d (score=%.2f, w=%.0f, irDelta=%.2f)",
                 tpl.numSamples, kTargetSamples, face.score, face.w, delta);
        }

        cam.setIrLed(false);
        if (tpl.numSamples < kTargetSamples) {
            cb_.onError(FaceError::TIMEOUT);
            return;
        }
        LOGI("IR Face enrollment complete for user %d (id=%d)", userId_, tpl.enrollmentId);
        (void)opId;
    }

    void doAuthenticate(int64_t operationId, bool detectOnly) {
        int64_t now = boottimeMs();
        if (!detectOnly && lockoutUntilMs_ > now) {
            cb_.onLockoutTimed(lockoutUntilMs_ - now);
            return;
        }

        auto tpls = TemplateStore::loadForUser(userId_);
        if (!detectOnly && tpls.empty()) {
            cb_.onError(FaceError::UNABLE_TO_PROCESS);
            return;
        }

        if (!g_ml.init()) {
            cb_.onError(FaceError::HW_UNAVAILABLE);
            return;
        }
        IrCameraPipeline cam;
        if (!cam.openSession(false)) {
            cb_.onError(FaceError::HW_UNAVAILABLE);
            return;
        }

        std::vector<uint8_t> rawOff, rawOn, normOn;
        int64_t deadline = boottimeMs() + 4000;
        constexpr float kMatchThreshold = 0.42f;
        bool sawFace = false;

        // Grab clean LED-OFF baseline, then turn IR LED ON and flush V4L2 ring buffer
        cam.setIrLed(false);
        (void)cam.grabFrame(rawOff, nullptr, 1);
        cam.setIrLed(true);
        int64_t lastLedRefreshMs = boottimeMs();
        (void)cam.grabFrame(rawOn, nullptr, 4);

        while (boottimeMs() < deadline) {
            if (cancelFlag_.load()) {
                cam.setIrLed(false);
                cb_.onError(FaceError::CANCELED);
                return;
            }

            int64_t nowMs = boottimeMs();
            if (nowMs - lastLedRefreshMs >= 750) {
                cam.setIrLed(true);
                lastLedRefreshMs = nowMs;
            }

            if (!cam.grabFrame(rawOn, nullptr, 0)) continue;

            FaceMlEngine::normalizeIr(rawOn, normOn);
            DetectedFace face {};
            if (!g_ml.detectLargestFace(normOn, IrCameraPipeline::kW, IrCameraPipeline::kH, face)) {
                BaseFrame bf {};
                bf.acquiredInfo = AcquiredInfo::NOT_DETECTED;
                cb_.onAuthenticationFrame(bf);
                continue;
            }

            double delta = faceRegionMean(rawOn, IrCameraPipeline::kW, IrCameraPipeline::kH, face) -
                           faceRegionMean(rawOff, IrCameraPipeline::kW, IrCameraPipeline::kH, face);
            if (delta < 3.5) {
                LOGW("Auth rejected by IR anti-spoof (irDelta=%.2f)", delta);
                BaseFrame bf {};
                bf.acquiredInfo = AcquiredInfo::INSUFFICIENT;
                cb_.onAuthenticationFrame(bf);
                continue;
            }

            sawFace = true;
            if (detectOnly) {
                cam.setIrLed(false);
                cb_.onInteractionDetected();
                return;
            }

            std::array<float, FaceMlEngine::kEmbDim> emb {};
            if (!g_ml.extractEmbedding(normOn, IrCameraPipeline::kW, IrCameraPipeline::kH, face, emb)) {
                continue;
            }

            float bestSim = -1.0f;
            int32_t matchedId = 0;
            int64_t matchedAid = 0;
            for (const auto& t : tpls) {
                for (uint32_t i = 0; i < t.numSamples; ++i) {
                    float sim = FaceMlEngine::cosineSim(emb, t.embeddings[i]);
                    if (sim > bestSim) {
                        bestSim = sim;
                        matchedId = t.enrollmentId;
                        matchedAid = t.authenticatorId;
                    }
                }
            }

            LOGI("Auth IR check: sim=%.3f (thresh=%.2f) irDelta=%.2f", bestSim, kMatchThreshold, delta);
            if (bestSim >= kMatchThreshold) {
                cam.setIrLed(false);
                failedAttempts_ = 0;
                lockoutUntilMs_ = 0;
                HardwareAuthToken hat {};
                hat.challenge = operationId;
                hat.userId = userId_;
                hat.authenticatorId = matchedAid;
                hat.authenticatorType = kHwAuthTypeFace;
                hat.timestampMs = boottimeMs();
                hat.mac.assign(32, 0); // Class 2 WEAK biometric does not require Gatekeeper HMAC
                cb_.onAuthenticationSucceeded(matchedId, hat);
                return;
            }
        }

        cam.setIrLed(false);

        if (detectOnly) {
            cb_.onError(FaceError::TIMEOUT);
            return;
        }
        if (sawFace) {
            failedAttempts_++;
            cb_.onAuthenticationFailed();
            if (failedAttempts_ >= 5) {
                lockoutUntilMs_ = boottimeMs() + 30000;
                cb_.onLockoutTimed(30000);
            }
        } else {
            cb_.onError(FaceError::TIMEOUT);
        }
    }

private:
    struct WorkItem {
        uint64_t opId;
        std::function<void(uint64_t)> fn;
    };

    void workerLoop() {
        while (true) {
            WorkItem item {};
            {
                std::unique_lock<std::mutex> lk(mu_);
                cv_.wait(lk, [&]() { return closing_ || !queue_.empty(); });
                if (closing_ && queue_.empty()) break;
                item = std::move(queue_.front());
                queue_.pop();
                currentOpId_ = item.opId;
                cancelFlag_.store(false);
            }
            item.fn(item.opId);
            {
                std::lock_guard<std::mutex> lk(mu_);
                currentOpId_ = 0;
            }
        }
    }

    int32_t userId_;
    SessionCallbackClient cb_;
    std::mutex mu_;
    std::condition_variable cv_;
    std::queue<WorkItem> queue_;
    std::thread worker_;
    bool closing_ = false;
    uint64_t nextOpId_ = 0;
    uint64_t currentOpId_ = 0;
    std::atomic<bool> cancelFlag_{false};
    int64_t challenge_ = 0;
    bool requireAttention_ = true;
    int failedAttempts_ = 0;
    int64_t lockoutUntilMs_ = 0;
};

// =============================================================================
// Binder Transaction Handlers (ICancellationSignal, ISession, IFace)
// =============================================================================
void* onCreatePassThrough(void* args) { return args; }

void onDestroyCancel(void* userData) {
    delete static_cast<CancelHandle*>(userData);
}

binder_status_t onTransactCancel(AIBinder* binder, transaction_code_t code,
                                 const AParcel*, AParcel* out) {
    auto* h = static_cast<CancelHandle*>(AIBinder_getUserData(binder));
    if (code == kTxGetInterfaceVersion) {
        AParcel_writeInt32(out, 0);
        return AParcel_writeInt32(out, kCommonAidlVersion);
    }
    if (code == kTxGetInterfaceHash) {
        AParcel_writeInt32(out, 0);
        return writeString(out, kCommonAidlHash);
    }
    if (code == kTxCancel) {
        if (h) {
            if (auto s = h->session.lock()) s->cancelOp(h->opId);
        }
        return AParcel_writeInt32(out, 0);
    }
    return STATUS_UNKNOWN_TRANSACTION;
}

AIBinder* makeCancelBinder(const std::shared_ptr<FaceSession>& sess, uint64_t opId) {
    auto* h = new CancelHandle{sess, opId};
    AIBinder* b = AIBinder_new(g_clsCancelSignal, h);
    if (b) g_binder.markVintfStability(b);
    return b;
}

struct SessionHolder {
    std::shared_ptr<FaceSession> sess;
};

void onDestroySession(void* userData) {
    auto* sh = static_cast<SessionHolder*>(userData);
    if (sh && sh->sess) sh->sess->shutdown();
    delete sh;
}

binder_status_t onTransactSession(AIBinder* binder, transaction_code_t code,
                                  const AParcel* in, AParcel* out) {
    auto* sh = static_cast<SessionHolder*>(AIBinder_getUserData(binder));
    if (!sh || !sh->sess) return STATUS_BAD_VALUE;
    auto sess = sh->sess;

    if (code == kTxGetInterfaceVersion) {
        AParcel_writeInt32(out, 0);
        return AParcel_writeInt32(out, kFaceAidlVersion);
    }
    if (code == kTxGetInterfaceHash) {
        AParcel_writeInt32(out, 0);
        return writeString(out, kFaceAidlHash);
    }

    switch (code) {
    case kTxSessGenerateChallenge:
        sess->enqueue([sess](uint64_t) { sess->doGenerateChallenge(); });
        return AParcel_writeInt32(out, 0);

    case kTxSessRevokeChallenge: {
        int64_t ch = 0;
        AParcel_readInt64(in, &ch);
        sess->enqueue([sess, ch](uint64_t) { sess->doRevokeChallenge(ch); });
        return AParcel_writeInt32(out, 0);
    }

    case kTxSessGetEnrollmentConfig: {
        int8_t etype = 0;
        AParcel_readByte(in, &etype);
        AParcel_writeInt32(out, 0);
        return AParcel_writeInt32(out, 0); // empty EnrollmentStageConfig[]
    }

    case kTxSessEnroll:
    case kTxSessEnrollWithContext:
    case kTxSessEnrollWithOptions: {
        ANativeWindow* previewWin = nullptr;
        if (code == kTxSessEnrollWithOptions) {
            // FaceEnrollOptions: hat, enrollmentType, features[], nativeHandlePreview, surfacePreview, context
            int32_t optNonNull = 0;
            if (AParcel_readInt32(in, &optNonNull) == STATUS_OK && optNonNull != 0) {
                int32_t optStart = AParcel_getDataPosition(in);
                int32_t optSize = 0;
                if (AParcel_readInt32(in, &optSize) == STATUS_OK && optSize >= 4) {
                    int32_t optEnd = optStart + optSize;
                    int32_t hatNonNull = 0;
                    if (AParcel_readInt32(in, &hatNonNull) == STATUS_OK && hatNonNull != 0) {
                        skipParcelable(in);
                    }
                    int8_t etype = 0;
                    AParcel_readByte(in, &etype);
                    std::vector<int8_t> feats;
                    auto byteAlloc = [](void* arr, int32_t len, int8_t** outBuf) -> bool {
                        auto* v = static_cast<std::vector<int8_t>*>(arr);
                        if (len <= 0) { v->clear(); *outBuf = nullptr; return true; }
                        v->resize(static_cast<size_t>(len));
                        *outBuf = v->data();
                        return true;
                    };
                    AParcel_readByteArray(in, &feats, byteAlloc);
                    int32_t nhNonNull = 0;
                    if (AParcel_readInt32(in, &nhNonNull) == STATUS_OK && nhNonNull != 0) {
                        skipParcelable(in);
                    }
                    if (AParcel_getDataPosition(in) < optEnd) {
                        int32_t surfNonNull = 0;
                        if (AParcel_readInt32(in, &surfNonNull) == STATUS_OK && surfNonNull != 0) {
                            binder_status_t src = ANativeWindow_readFromParcel(in, &previewWin);
                            if (src != STATUS_OK) {
                                LOGW("ANativeWindow_readFromParcel(surfacePreview) failed: %d", src);
                                previewWin = nullptr;
                            }
                        }
                    }
                }
            }
        }
        uint64_t opId = sess->enqueue([sess, previewWin](uint64_t id) {
            sess->doEnroll(id, previewWin);
        });
        AIBinder* cb = makeCancelBinder(sess, opId);
        AParcel_writeInt32(out, 0);
        binder_status_t rc = AParcel_writeStrongBinder(out, cb);
        if (cb) AIBinder_decStrong(cb);
        return rc;
    }

    case kTxSessAuthenticate:
    case kTxSessAuthenticateWithContext: {
        int64_t opIdArg = 0;
        AParcel_readInt64(in, &opIdArg);
        uint64_t opId = sess->enqueue([sess, opIdArg](uint64_t) {
            sess->doAuthenticate(opIdArg, false);
        });
        AIBinder* cb = makeCancelBinder(sess, opId);
        AParcel_writeInt32(out, 0);
        binder_status_t rc = AParcel_writeStrongBinder(out, cb);
        if (cb) AIBinder_decStrong(cb);
        return rc;
    }

    case kTxSessDetectInteraction:
    case kTxSessDetectInteractionWithContext: {
        uint64_t opId = sess->enqueue([sess](uint64_t) {
            sess->doAuthenticate(0, true);
        });
        AIBinder* cb = makeCancelBinder(sess, opId);
        AParcel_writeInt32(out, 0);
        binder_status_t rc = AParcel_writeStrongBinder(out, cb);
        if (cb) AIBinder_decStrong(cb);
        return rc;
    }

    case kTxSessEnumerateEnrollments:
        sess->enqueue([sess](uint64_t) { sess->doEnumerate(); });
        return AParcel_writeInt32(out, 0);

    case kTxSessRemoveEnrollments: {
        std::vector<int32_t> ids;
        auto alloc = [](void* arr, int32_t len, int32_t** outBuf) -> bool {
            auto* v = static_cast<std::vector<int32_t>*>(arr);
            if (len <= 0) { v->clear(); *outBuf = nullptr; return true; }
            v->resize(static_cast<size_t>(len));
            *outBuf = v->data();
            return true;
        };
        AParcel_readInt32Array(in, &ids, alloc);
        sess->enqueue([sess, ids = std::move(ids)](uint64_t) { sess->doRemove(ids); });
        return AParcel_writeInt32(out, 0);
    }

    case kTxSessGetFeatures:
        sess->enqueue([sess](uint64_t) { sess->doGetFeatures(); });
        return AParcel_writeInt32(out, 0);

    case kTxSessSetFeature: {
        int32_t hatNonNull = 0;
        AParcel_readInt32(in, &hatNonNull);
        if (hatNonNull) skipParcelable(in);
        int8_t feat = 0;
        bool enabled = false;
        AParcel_readByte(in, &feat);
        AParcel_readBool(in, &enabled);
        sess->enqueue([sess, feat, enabled](uint64_t) {
            sess->doSetFeature(static_cast<Feature>(feat), enabled);
        });
        return AParcel_writeInt32(out, 0);
    }

    case kTxSessGetAuthenticatorId:
        sess->enqueue([sess](uint64_t) { sess->doGetAuthenticatorId(); });
        return AParcel_writeInt32(out, 0);

    case kTxSessInvalidateAuthenticatorId:
        sess->enqueue([sess](uint64_t) { sess->doInvalidateAuthenticatorId(); });
        return AParcel_writeInt32(out, 0);

    case kTxSessResetLockout:
        sess->enqueue([sess](uint64_t) { sess->doResetLockout(); });
        return AParcel_writeInt32(out, 0);

    case kTxSessOnContextChanged:
        return AParcel_writeInt32(out, 0);

    case kTxSessClose:
        sess->enqueue([sess](uint64_t) { sess->doClose(); });
        return AParcel_writeInt32(out, 0);

    default:
        LOGW("ISession unhandled tx=%u", code);
        return STATUS_UNKNOWN_TRANSACTION;
    }
}

binder_status_t onTransactFace(AIBinder*, transaction_code_t code,
                               const AParcel* in, AParcel* out) {
    if (code == kTxGetInterfaceVersion) {
        AParcel_writeInt32(out, 0);
        return AParcel_writeInt32(out, kFaceAidlVersion);
    }
    if (code == kTxGetInterfaceHash) {
        AParcel_writeInt32(out, 0);
        return writeString(out, kFaceAidlHash);
    }

    if (code == kTxFaceGetSensorProps) {
        SensorProps sp {};
        sp.commonProps.sensorId = kSensorId;
        sp.commonProps.sensorStrength = SensorStrength::WEAK;
        sp.commonProps.maxEnrollmentsPerUser = 1;
        sp.commonProps.componentInfo.push_back({
            "ov9734_ir_face", "OV9734+PM8350C", "1.0", "x13s-ir-0", "gbos-1.0"
        });
        sp.sensorType = FaceSensorType::IR;
        sp.halControlsPreview = false;
        sp.supportsDetectInteraction = true;

        std::vector<SensorProps> list = {sp};
        auto writeElem = [](AParcel* p, const void* arr, size_t idx) -> binder_status_t {
            const auto* v = static_cast<const std::vector<SensorProps>*>(arr);
            binder_status_t rc = AParcel_writeInt32(p, 1);
            if (rc != STATUS_OK) return rc;
            return (*v)[idx].writeToParcel(p);
        };
        AParcel_writeInt32(out, 0);
        return AParcel_writeParcelableArray(out, &list, 1, writeElem);
    }

    if (code == kTxFaceCreateSession) {
        int32_t sensorId = 0, userId = 0;
        AIBinder* cbBinder = nullptr;
        AParcel_readInt32(in, &sensorId);
        AParcel_readInt32(in, &userId);
        AParcel_readStrongBinder(in, &cbBinder);
        LOGI("IFace::createSession(sensorId=%d, userId=%d)", sensorId, userId);

        auto sess = std::make_shared<FaceSession>(sensorId, userId, cbBinder);
        if (cbBinder) AIBinder_decStrong(cbBinder);

        auto* sh = new SessionHolder{sess};
        AIBinder* sessBinder = AIBinder_new(g_clsSession, sh);
        if (sessBinder) g_binder.markVintfStability(sessBinder);

        AParcel_writeInt32(out, 0);
        binder_status_t rc = AParcel_writeStrongBinder(out, sessBinder);
        if (sessBinder) AIBinder_decStrong(sessBinder);
        return rc;
    }

    return STATUS_UNKNOWN_TRANSACTION;
}

void onDestroyNoop(void*) {}

binder_status_t onTransactStub(AIBinder*, transaction_code_t, const AParcel*, AParcel*) {
    return STATUS_UNKNOWN_TRANSACTION;
}

} // namespace

int main() {
    signal(SIGPIPE, SIG_IGN);
    LOGI("Starting ThinkPad X13s OV9734 IR Face AIDL V4 HAL...");

    if (!g_binder.init()) return 1;
    g_binder.setThreadPoolMax(4);

    g_clsFace = AIBinder_Class_define(kDescIFace, onCreatePassThrough, onDestroyNoop, onTransactFace);
    g_clsSession = AIBinder_Class_define(kDescISession, onCreatePassThrough, onDestroySession, onTransactSession);
    g_clsSessionCallback = AIBinder_Class_define(kDescISessionCallback, onCreatePassThrough, onDestroyNoop, onTransactStub);
    g_clsCancelSignal = AIBinder_Class_define(kDescICancellationSignal, onCreatePassThrough, onDestroyCancel, onTransactCancel);

    AIBinder* svc = AIBinder_new(g_clsFace, nullptr);
    g_binder.markVintfStability(svc);
    binder_status_t rc = g_binder.addService(svc, kServiceInstance);
    AIBinder_decStrong(svc);
    if (rc != STATUS_OK) {
        LOGE("AServiceManager_addService(%s) failed: %d", kServiceInstance, rc);
        return 1;
    }

    LOGI("Registered %s (V4, hash=%s, WEAK/IR)", kServiceInstance, kFaceAidlHash);
    g_binder.joinThreadPool();
    return 0;
}
