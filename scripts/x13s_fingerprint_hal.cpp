/*
 * x13s_fingerprint_hal.cpp
 *
 * Native Android 17 (AIDL V5) Biometrics Fingerprint HAL for the Lenovo ThinkPad X13s
 * (Qualcomm Snapdragon 8cx Gen 3 / sc8280xp) Synaptics Prometheus Match-in-Sensor (MIS)
 * USB Fingerprint Reader (VID 0x06cb, PID 0x00fc and all Synaptics Prometheus BMKT PIDs).
 *
 * Implements:
 *   - android.hardware.biometrics.fingerprint.IFingerprint/default (V5)
 *   - android.hardware.biometrics.fingerprint.ISession (V5, all 22 transactions)
 *   - android.hardware.biometrics.fingerprint.ISessionCallback (V5 client)
 *   - android.hardware.biometrics.common.ICancellationSignal (V4)
 *
 * Transport:
 *   - Direct Linux kernel usbfs (/dev/bus/usb/BBB/DDD via <linux/usbdevice_fs.h>)
 *   - Zero external dependencies beyond Android LLNDK (libbinder_ndk, liblog, libc, libm, libdl)
 *   - Interrupt-driven async URB wait multiplexed with eventfd cancellation (0% idle CPU, <1ms cancel)
 *   - Synaptics BMKT protocol derived from upstream libfprint (drivers/synaptics)
 *
 * Template storage:
 *   - All biometric templates live exclusively inside the Synaptics chip's internal flash
 *     under BMKT user IDs "gbos_u<androidUserId>_e<enrollmentId>" (finger_id=1), never
 *     touching non-Googlebook templates (e.g., Windows/Linux dual-boot prints).
 */

#include <android/binder_ibinder.h>
#include <android/binder_parcel.h>
#include <android/binder_status.h>
#include <android/log.h>

#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/usbdevice_fs.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <functional>
#include <memory>
#include <mutex>
#include <queue>
#include <set>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#define LOG_TAG "x13s_fp_hal"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO,  LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN,  LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#define LOGD(...) __android_log_print(ANDROID_LOG_DEBUG, LOG_TAG, __VA_ARGS__)

namespace {

// =============================================================================
// Runtime-resolved LLNDK libbinder_ndk.so symbols (not in app NDK stubs)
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
            LOGE("Failed resolving libbinder_ndk symbols: vintf=%p add=%p max=%p join=%p",
                 markVintfStability, addService, setThreadPoolMax, joinThreadPool);
            return false;
        }
        return true;
    }
};

BinderRuntime g_binder;

// =============================================================================
// Android 17 Biometrics AIDL V5 / Common V4 Descriptors, Hashes & Enums
// =============================================================================
constexpr const char* kDescIFingerprint =
    "android.hardware.biometrics.fingerprint.IFingerprint";
constexpr const char* kDescISession =
    "android.hardware.biometrics.fingerprint.ISession";
constexpr const char* kDescISessionCallback =
    "android.hardware.biometrics.fingerprint.ISessionCallback";
constexpr const char* kDescICancellationSignal =
    "android.hardware.biometrics.common.ICancellationSignal";

constexpr const char* kServiceInstance =
    "android.hardware.biometrics.fingerprint.IFingerprint/default";

constexpr int32_t kFingerprintAidlVersion = 5;
constexpr const char* kFingerprintAidlHash =
    "0a40e5aa0a942c5a4e577ffa6ade668ac294e269";

constexpr int32_t kCommonAidlVersion = 4;
constexpr const char* kCommonAidlHash =
    "8a6cd86630181a4df6f20056259ec200ffe39209";

constexpr uint32_t kTxGetInterfaceVersion = FIRST_CALL_TRANSACTION + 0x00fffffe; // 0x00ffffff
constexpr uint32_t kTxGetInterfaceHash    = FIRST_CALL_TRANSACTION + 0x00fffffd; // 0x00fffffe

// IFingerprint V5 transaction codes
constexpr uint32_t kTxFpGetSensorProps = FIRST_CALL_TRANSACTION + 0; // 1
constexpr uint32_t kTxFpCreateSession  = FIRST_CALL_TRANSACTION + 1; // 2

// ISession V5 transaction codes (verified against Android 17 cf_fingerprint_hal)
constexpr uint32_t kTxSessGenerateChallenge            = 1;
constexpr uint32_t kTxSessRevokeChallenge              = 2;
constexpr uint32_t kTxSessEnroll                       = 3;
constexpr uint32_t kTxSessAuthenticate                 = 4;
constexpr uint32_t kTxSessDetectInteraction            = 5;
constexpr uint32_t kTxSessEnumerateEnrollments         = 6;
constexpr uint32_t kTxSessRemoveEnrollments            = 7;
constexpr uint32_t kTxSessGetAuthenticatorId           = 8;
constexpr uint32_t kTxSessInvalidateAuthenticatorId    = 9;
constexpr uint32_t kTxSessResetLockout                 = 10;
constexpr uint32_t kTxSessClose                        = 11;
constexpr uint32_t kTxSessOnPointerDown                = 12;
constexpr uint32_t kTxSessOnPointerUp                  = 13;
constexpr uint32_t kTxSessOnUiReady                    = 14;
constexpr uint32_t kTxSessAuthenticateWithContext      = 15;
constexpr uint32_t kTxSessEnrollWithContext            = 16;
constexpr uint32_t kTxSessDetectInteractionWithContext = 17;
constexpr uint32_t kTxSessOnPointerDownWithContext     = 18;
constexpr uint32_t kTxSessOnPointerUpWithContext       = 19;
constexpr uint32_t kTxSessOnContextChanged             = 20;
constexpr uint32_t kTxSessOnPointerCancelWithContext   = 21;
constexpr uint32_t kTxSessSetIgnoreDisplayTouches      = 22;

// ISessionCallback V5 transaction codes
constexpr uint32_t kCbOnChallengeGenerated        = 1;
constexpr uint32_t kCbOnChallengeRevoked          = 2;
constexpr uint32_t kCbOnAcquired                  = 3;
constexpr uint32_t kCbOnError                     = 4;
constexpr uint32_t kCbOnEnrollmentProgress        = 5;
constexpr uint32_t kCbOnAuthenticationSucceeded   = 6;
constexpr uint32_t kCbOnAuthenticationFailed      = 7;
constexpr uint32_t kCbOnLockoutTimed              = 8;
constexpr uint32_t kCbOnLockoutPermanent          = 9;
constexpr uint32_t kCbOnLockoutCleared            = 10;
constexpr uint32_t kCbOnInteractionDetected       = 11;
constexpr uint32_t kCbOnEnrollmentsEnumerated     = 12;
constexpr uint32_t kCbOnEnrollmentsRemoved        = 13;
constexpr uint32_t kCbOnAuthenticatorIdRetrieved  = 14;
constexpr uint32_t kCbOnAuthenticatorIdInvalidated = 15;
constexpr uint32_t kCbOnSessionClosed             = 16;

// ICancellationSignal V4 transaction codes
constexpr uint32_t kTxCancel = 1;

// Biometrics enums
enum class SensorStrength : int8_t {
    CONVENIENCE = 0,
    WEAK = 1,
    STRONG = 2,
};

enum class FingerprintSensorType : int8_t {
    UNKNOWN = 0,
    REAR = 1,
    UDFPS_ULTRASONIC = 2,
    UDFPS_OPTICAL = 3,
    POWER_BUTTON = 4,
    HOME_BUTTON = 5,
};

enum class AcquiredInfo : int8_t {
    UNKNOWN = 0,
    GOOD = 1,
    PARTIAL = 2,
    INSUFFICIENT = 3,
    SENSOR_DIRTY = 4,
    TOO_SLOW = 5,
    TOO_FAST = 6,
    VENDOR = 7,
    START = 8,
    TOO_DARK = 9,
    TOO_BRIGHT = 10,
    IMMOBILE = 11,
    RETRYING_CAPTURE = 12,
    LIFT_TOO_SOON = 13,
    POWER_PRESS = 14,
};

enum class FpError : int8_t {
    UNKNOWN = 0,
    HW_UNAVAILABLE = 1,
    UNABLE_TO_PROCESS = 2,
    TIMEOUT = 3,
    NO_SPACE = 4,
    CANCELED = 5,
    UNABLE_TO_REMOVE = 6,
    VENDOR = 7,
    BAD_CALIBRATION = 8,
    POWER_BUTTON_PRESSED = 9,
};

constexpr int32_t kHwAuthTypeFingerprint = 2;

// Global binder classes
AIBinder_Class* g_clsFingerprint = nullptr;
AIBinder_Class* g_clsSession = nullptr;
AIBinder_Class* g_clsSessionCallback = nullptr;
AIBinder_Class* g_clsCancelSignal = nullptr;

// =============================================================================
// Utility Helpers (time, random, parceling)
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
            ssize_t n = read(fd, &val, sizeof(val));
            if (n != sizeof(val)) val = 0;
        }
        if (val == 0) {
            val = (boottimeMs() << 17) ^ static_cast<int64_t>(getpid() * 0x9e3779b97f4a7c15ULL);
        }
    }
    if (fd >= 0) close(fd);
    return val ? val : 1;
}

binder_status_t writeString(AParcel* p, const std::string& s) {
    return AParcel_writeString(p, s.c_str(), static_cast<int32_t>(s.size()));
}

binder_status_t writeOkStatus(AParcel* out) {
    AStatus* st = AStatus_newOk();
    binder_status_t rc = AParcel_writeStatusHeader(out, st);
    AStatus_delete(st);
    return rc;
}

binder_status_t skipNullableParcelable(const AParcel* in) {
    int32_t nonNull = 0;
    binder_status_t rc = AParcel_readInt32(in, &nonNull);
    if (rc != STATUS_OK) return rc;
    if (nonNull == 0) return STATUS_OK;

    int32_t startPos = AParcel_getDataPosition(in);
    int32_t size = 0;
    rc = AParcel_readInt32(in, &size);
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

    binder_status_t writeToParcel(AParcel* p) const {
        int32_t startPos = AParcel_getDataPosition(p);
        binder_status_t rc = AParcel_writeInt32(p, 0);
        if (rc != STATUS_OK) return rc;

        if ((rc = AParcel_writeInt64(p, challenge)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt64(p, userId)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt64(p, authenticatorId)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(p, authenticatorType)) != STATUS_OK) return rc;

        // Timestamp parcelable (non-null marker + size + int64 milliSeconds)
        if ((rc = AParcel_writeInt32(p, 1)) != STATUS_OK) return rc;
        int32_t tsStart = AParcel_getDataPosition(p);
        if ((rc = AParcel_writeInt32(p, 0)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt64(p, timestampMs)) != STATUS_OK) return rc;
        int32_t tsEnd = AParcel_getDataPosition(p);
        AParcel_setDataPosition(p, tsStart);
        AParcel_writeInt32(p, tsEnd - tsStart);
        AParcel_setDataPosition(p, tsEnd);

        const int8_t* macPtr = mac.empty() ? nullptr : reinterpret_cast<const int8_t*>(mac.data());
        if ((rc = AParcel_writeByteArray(p, macPtr, static_cast<int32_t>(mac.size()))) != STATUS_OK)
            return rc;

        int32_t endPos = AParcel_getDataPosition(p);
        AParcel_setDataPosition(p, startPos);
        AParcel_writeInt32(p, endPos - startPos);
        AParcel_setDataPosition(p, endPos);
        return STATUS_OK;
    }

    static bool byteAlloc(void* arrayData, int32_t length, int8_t** outBuf) {
        auto* vec = static_cast<std::vector<uint8_t>*>(arrayData);
        if (length < 0) {
            vec->clear();
            *outBuf = nullptr;
            return true;
        }
        vec->resize(static_cast<size_t>(length));
        *outBuf = length ? reinterpret_cast<int8_t*>(vec->data()) : nullptr;
        return true;
    }

    binder_status_t readFromParcel(const AParcel* p) {
        int32_t nonNull = 0;
        binder_status_t rc = AParcel_readInt32(p, &nonNull);
        if (rc != STATUS_OK) return rc;
        if (nonNull == 0) return STATUS_UNEXPECTED_NULL;

        int32_t startPos = AParcel_getDataPosition(p);
        int32_t size = 0;
        rc = AParcel_readInt32(p, &size);
        if (rc != STATUS_OK || size < 4) return STATUS_BAD_VALUE;
        int32_t endPos = startPos + size;

        auto hasMore = [&]() { return AParcel_getDataPosition(p) < endPos; };

        if (hasMore() && (rc = AParcel_readInt64(p, &challenge)) != STATUS_OK) return rc;
        if (hasMore() && (rc = AParcel_readInt64(p, &userId)) != STATUS_OK) return rc;
        if (hasMore() && (rc = AParcel_readInt64(p, &authenticatorId)) != STATUS_OK) return rc;
        if (hasMore() && (rc = AParcel_readInt32(p, &authenticatorType)) != STATUS_OK) return rc;
        if (hasMore()) {
            int32_t tsNonNull = 0;
            if ((rc = AParcel_readInt32(p, &tsNonNull)) != STATUS_OK) return rc;
            if (tsNonNull != 0) {
                int32_t tsStart = AParcel_getDataPosition(p);
                int32_t tsSize = 0;
                if ((rc = AParcel_readInt32(p, &tsSize)) != STATUS_OK || tsSize < 4)
                    return STATUS_BAD_VALUE;
                if (AParcel_getDataPosition(p) < tsStart + tsSize) {
                    if ((rc = AParcel_readInt64(p, &timestampMs)) != STATUS_OK) return rc;
                }
                AParcel_setDataPosition(p, tsStart + tsSize);
            }
        }
        if (hasMore()) {
            if ((rc = AParcel_readByteArray(p, &mac, byteAlloc)) != STATUS_OK) return rc;
        }
        AParcel_setDataPosition(p, endPos);
        return STATUS_OK;
    }
};

struct ComponentInfo {
    std::string componentId;
    std::string hardwareVersion;
    std::string firmwareVersion;
    std::string serialNumber;
    std::string softwareVersion;

    binder_status_t writeToParcel(AParcel* p) const {
        int32_t start = AParcel_getDataPosition(p);
        binder_status_t rc = AParcel_writeInt32(p, 0);
        if (rc != STATUS_OK) return rc;
        if ((rc = writeString(p, componentId)) != STATUS_OK) return rc;
        if ((rc = writeString(p, hardwareVersion)) != STATUS_OK) return rc;
        if ((rc = writeString(p, firmwareVersion)) != STATUS_OK) return rc;
        if ((rc = writeString(p, serialNumber)) != STATUS_OK) return rc;
        if ((rc = writeString(p, softwareVersion)) != STATUS_OK) return rc;
        int32_t end = AParcel_getDataPosition(p);
        AParcel_setDataPosition(p, start);
        AParcel_writeInt32(p, end - start);
        AParcel_setDataPosition(p, end);
        return STATUS_OK;
    }
};

struct SensorLocation {
    int32_t displayId = 0;
    int32_t sensorLocationX = 0;
    int32_t sensorLocationY = 0;
    int32_t sensorRadius = 0;
    std::string display;
    int8_t sensorShape = 0; // CIRCLE

    binder_status_t writeToParcel(AParcel* p) const {
        int32_t start = AParcel_getDataPosition(p);
        binder_status_t rc = AParcel_writeInt32(p, 0);
        if (rc != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(p, displayId)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(p, sensorLocationX)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(p, sensorLocationY)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(p, sensorRadius)) != STATUS_OK) return rc;
        if ((rc = writeString(p, display)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeByte(p, sensorShape)) != STATUS_OK) return rc;
        // Nullable SensorLocationData = nullopt
        if ((rc = AParcel_writeInt32(p, 0)) != STATUS_OK) return rc;
        int32_t end = AParcel_getDataPosition(p);
        AParcel_setDataPosition(p, start);
        AParcel_writeInt32(p, end - start);
        AParcel_setDataPosition(p, end);
        return STATUS_OK;
    }
};

struct CommonProps {
    int32_t sensorId = 0;
    SensorStrength sensorStrength = SensorStrength::WEAK;
    int32_t maxEnrollmentsPerUser = 5;
    std::vector<ComponentInfo> componentInfo;

    static binder_status_t writeCompElem(AParcel* p, const void* arr, size_t idx) {
        const auto* v = static_cast<const std::vector<ComponentInfo>*>(arr);
        binder_status_t rc = AParcel_writeInt32(p, 1);
        if (rc != STATUS_OK) return rc;
        return (*v)[idx].writeToParcel(p);
    }

    binder_status_t writeToParcel(AParcel* p) const {
        int32_t start = AParcel_getDataPosition(p);
        binder_status_t rc = AParcel_writeInt32(p, 0);
        if (rc != STATUS_OK) return rc;
        if ((rc = AParcel_writeInt32(p, sensorId)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeByte(p, static_cast<int8_t>(sensorStrength))) != STATUS_OK)
            return rc;
        if ((rc = AParcel_writeInt32(p, maxEnrollmentsPerUser)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeParcelableArray(
                 p, &componentInfo, static_cast<int32_t>(componentInfo.size()), writeCompElem)) !=
            STATUS_OK)
            return rc;
        int32_t end = AParcel_getDataPosition(p);
        AParcel_setDataPosition(p, start);
        AParcel_writeInt32(p, end - start);
        AParcel_setDataPosition(p, end);
        return STATUS_OK;
    }
};

struct SensorProps {
    CommonProps commonProps;
    FingerprintSensorType sensorType = FingerprintSensorType::POWER_BUTTON;
    std::vector<SensorLocation> sensorLocations;
    bool supportsNavigationGestures = false;
    bool supportsDetectInteraction = false;
    bool halHandlesDisplayTouches = false;
    bool halControlsIllumination = false;

    static binder_status_t writeLocElem(AParcel* p, const void* arr, size_t idx) {
        const auto* v = static_cast<const std::vector<SensorLocation>*>(arr);
        binder_status_t rc = AParcel_writeInt32(p, 1);
        if (rc != STATUS_OK) return rc;
        return (*v)[idx].writeToParcel(p);
    }

    binder_status_t writeToParcel(AParcel* p) const {
        int32_t start = AParcel_getDataPosition(p);
        binder_status_t rc = AParcel_writeInt32(p, 0);
        if (rc != STATUS_OK) return rc;
        // CommonProps (non-null)
        if ((rc = AParcel_writeInt32(p, 1)) != STATUS_OK) return rc;
        if ((rc = commonProps.writeToParcel(p)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeByte(p, static_cast<int8_t>(sensorType))) != STATUS_OK) return rc;
        if ((rc = AParcel_writeParcelableArray(
                 p, &sensorLocations, static_cast<int32_t>(sensorLocations.size()),
                 writeLocElem)) != STATUS_OK)
            return rc;
        if ((rc = AParcel_writeBool(p, supportsNavigationGestures)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeBool(p, supportsDetectInteraction)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeBool(p, halHandlesDisplayTouches)) != STATUS_OK) return rc;
        if ((rc = AParcel_writeBool(p, halControlsIllumination)) != STATUS_OK) return rc;
        // Nullable TouchDetectionParameters = nullopt
        if ((rc = AParcel_writeInt32(p, 0)) != STATUS_OK) return rc;

        int32_t end = AParcel_getDataPosition(p);
        AParcel_setDataPosition(p, start);
        AParcel_writeInt32(p, end - start);
        AParcel_setDataPosition(p, end);
        return STATUS_OK;
    }
};

// =============================================================================
// ISessionCallback V5 Client Wrapper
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

    bool valid() const { return binder_ != nullptr; }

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

    void onAcquired(AcquiredInfo info, int32_t vendorCode) {
        call(kCbOnAcquired, [&](AParcel* in) {
            binder_status_t rc = AParcel_writeByte(in, static_cast<int8_t>(info));
            if (rc != STATUS_OK) return rc;
            return AParcel_writeInt32(in, vendorCode);
        });
    }

    void onError(FpError err, int32_t vendorCode) {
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
            rc = AParcel_writeInt32(in, 1);
            if (rc != STATUS_OK) return rc;
            return hat.writeToParcel(in);
        });
    }

    void onAuthenticationFailed() {
        call(kCbOnAuthenticationFailed, [](AParcel*) { return STATUS_OK; });
    }

    void onLockoutTimed(int64_t durationMillis) {
        call(kCbOnLockoutTimed, [&](AParcel* in) {
            return AParcel_writeInt64(in, durationMillis);
        });
    }

    void onLockoutPermanent() {
        call(kCbOnLockoutPermanent, [](AParcel*) { return STATUS_OK; });
    }

    void onLockoutCleared() {
        call(kCbOnLockoutCleared, [](AParcel*) { return STATUS_OK; });
    }

    void onInteractionDetected() {
        call(kCbOnInteractionDetected, [](AParcel*) { return STATUS_OK; });
    }

    void onEnrollmentsEnumerated(const std::vector<int32_t>& ids) {
        call(kCbOnEnrollmentsEnumerated, [&](AParcel* in) {
            const int32_t* ptr = ids.empty() ? nullptr : ids.data();
            return AParcel_writeInt32Array(in, ptr, static_cast<int32_t>(ids.size()));
        });
    }

    void onEnrollmentsRemoved(const std::vector<int32_t>& ids) {
        call(kCbOnEnrollmentsRemoved, [&](AParcel* in) {
            const int32_t* ptr = ids.empty() ? nullptr : ids.data();
            return AParcel_writeInt32Array(in, ptr, static_cast<int32_t>(ids.size()));
        });
    }

    void onAuthenticatorIdRetrieved(int64_t authId) {
        call(kCbOnAuthenticatorIdRetrieved, [&](AParcel* in) {
            return AParcel_writeInt64(in, authId);
        });
    }

    void onAuthenticatorIdInvalidated(int64_t authId) {
        call(kCbOnAuthenticatorIdInvalidated, [&](AParcel* in) {
            return AParcel_writeInt64(in, authId);
        });
    }

    void onSessionClosed() {
        call(kCbOnSessionClosed, [](AParcel*) { return STATUS_OK; });
    }

private:
    template <typename Fn>
    void call(uint32_t code, Fn&& writeArgs) {
        if (!binder_) return;
        AParcel* in = nullptr;
        AParcel* out = nullptr;
        binder_status_t rc = AIBinder_prepareTransaction(binder_, &in);
        if (rc != STATUS_OK) {
            LOGE("ISessionCallback prepareTransaction(%u) failed: %d", code, rc);
            return;
        }
        rc = writeArgs(in);
        if (rc != STATUS_OK) {
            LOGE("ISessionCallback writeArgs(%u) failed: %d", code, rc);
            AParcel_delete(in);
            return;
        }
        rc = AIBinder_transact(binder_, code, &in, &out, 0);
        if (rc != STATUS_OK) {
            LOGW("ISessionCallback transact(%u) failed: %d", code, rc);
        } else if (out) {
            AStatus* st = nullptr;
            if (AParcel_readStatusHeader(out, &st) == STATUS_OK && st) {
                if (!AStatus_isOk(st)) {
                    LOGW("ISessionCallback(%u) remote status err=%d msg=%s",
                         code, AStatus_getExceptionCode(st),
                         AStatus_getMessage(st) ? AStatus_getMessage(st) : "");
                }
                AStatus_delete(st);
            }
        }
        if (out) AParcel_delete(out);
        if (in) AParcel_delete(in);
    }

    AIBinder* binder_ = nullptr;
};

// =============================================================================
// Cancellation Token + ICancellationSignal V4
// =============================================================================
struct CancelToken {
    std::atomic<bool> cancelled{false};
    int efd = -1;

    CancelToken() {
        efd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    }

    ~CancelToken() {
        if (efd >= 0) close(efd);
    }

    void cancel() {
        bool expected = false;
        if (cancelled.compare_exchange_strong(expected, true)) {
            if (efd >= 0) {
                uint64_t one = 1;
                ssize_t unused = write(efd, &one, sizeof(one));
                (void)unused;
            }
        }
    }
};

struct CancelBinderData {
    std::shared_ptr<CancelToken> token;
};

void* cancelOnCreate(void* args) { return args; }
void cancelOnDestroy(void* userData) { delete static_cast<CancelBinderData*>(userData); }

binder_status_t cancelOnTransact(AIBinder* binder, transaction_code_t code,
                                 const AParcel* /*in*/, AParcel* out) {
    auto* data = static_cast<CancelBinderData*>(AIBinder_getUserData(binder));
    if (code == kTxCancel) {
        if (data && data->token) {
            LOGI("ICancellationSignal::cancel() received");
            data->token->cancel();
        }
        return writeOkStatus(out);
    }
    if (code == kTxGetInterfaceVersion) {
        binder_status_t rc = writeOkStatus(out);
        return rc == STATUS_OK ? AParcel_writeInt32(out, kCommonAidlVersion) : rc;
    }
    if (code == kTxGetInterfaceHash) {
        binder_status_t rc = writeOkStatus(out);
        return rc == STATUS_OK ? writeString(out, kCommonAidlHash) : rc;
    }
    return STATUS_UNKNOWN_TRANSACTION;
}

AIBinder* makeCancelBinder(std::shared_ptr<CancelToken> token) {
    auto* d = new CancelBinderData{std::move(token)};
    AIBinder* b = AIBinder_new(g_clsCancelSignal, d);
    if (b) g_binder.markVintfStability(b);
    return b;
}

// =============================================================================
// Synaptics Prometheus Match-in-Sensor (BMKT) USB Driver
// =============================================================================
constexpr uint16_t kSynapticsVid = 0x06cb;
constexpr uint16_t kSynapticsPids[] = {
    0x00BD, 0x00C2, 0x00C4, 0x00C6, 0x00DF, 0x00E9, 0x00F0, 0x00F9,
    0x00FC, 0x0100, 0x0103, 0x0104, 0x0106, 0x0107, 0x0108, 0x0109,
    0x010A, 0x010B, 0x010D, 0x010E, 0x0123, 0x0124, 0x0126, 0x0129,
    0x015F, 0x0168, 0x0169, 0x016C, 0x0173, 0x0174, 0x019D, 0x019F,
    0x01A0, 0x01A4,
};

constexpr uint8_t kUsbEpRequest   = 0x01;
constexpr uint8_t kUsbEpReply     = 0x81;
constexpr uint8_t kUsbEpInterrupt = 0x83;
constexpr uint8_t kUsbAsyncMsgPending = 0x04;
constexpr size_t  kUsbIntDataSize = 7;
constexpr size_t  kMaxTransferLen = 266; // 263 + 1 + 2

constexpr uint8_t kSensorCmdGetVersion   = 0x01;
constexpr uint8_t kSensorCmdAceCommand   = 0xA7;
constexpr uint8_t kSensorCmdAsyncMsgRead = 0xA8;

constexpr uint8_t kBmktHeaderId = 0xFE;
constexpr size_t  kBmktMaxUserIdLen = 100;

// BMKT commands
constexpr uint8_t kBmktCmdFpsInit             = 0x11;
constexpr uint8_t kBmktCmdCancelOp            = 0x41;
constexpr uint8_t kBmktCmdEnrollUser          = 0x51;
constexpr uint8_t kBmktCmdIdUser              = 0x61;
constexpr uint8_t kBmktCmdGetTemplateRecords  = 0x71;
constexpr uint8_t kBmktCmdGetNextQueryResp    = 0x72;
constexpr uint8_t kBmktCmdGetDbCapacity       = 0x74;
constexpr uint8_t kBmktCmdDelUserFp           = 0x81;

// BMKT responses & events
constexpr uint8_t kBmktRspFpsInitFail         = 0x12;
constexpr uint8_t kBmktRspFpsInitOk           = 0x13;
constexpr uint8_t kBmktRspCancelOpOk          = 0x42;
constexpr uint8_t kBmktRspCancelOpFail        = 0x43;
constexpr uint8_t kBmktRspEnrollReady         = 0x54;
constexpr uint8_t kBmktRspEnrollReport        = 0x55;
constexpr uint8_t kBmktRspEnrollPaused        = 0x56;
constexpr uint8_t kBmktRspEnrollResumed       = 0x57;
constexpr uint8_t kBmktRspEnrollFail          = 0x58;
constexpr uint8_t kBmktRspEnrollOk            = 0x59;
constexpr uint8_t kBmktRspCaptureComplete     = 0x60;
constexpr uint8_t kBmktRspIdReady             = 0x62;
constexpr uint8_t kBmktRspIdFail              = 0x63;
constexpr uint8_t kBmktRspIdOk                = 0x64;
constexpr uint8_t kBmktRspTemplateRecords     = 0x75;
constexpr uint8_t kBmktRspQueryRespComplete   = 0x76;
constexpr uint8_t kBmktRspDbCapacity          = 0x78;
constexpr uint8_t kBmktRspQueryFail           = 0x79;
constexpr uint8_t kBmktRspDelUserFpFail       = 0x82;
constexpr uint8_t kBmktRspDelUserFpOk         = 0x83;
constexpr uint8_t kBmktRspDeleteProgress      = 0x87;
constexpr uint8_t kBmktEvtFingerReport        = 0x91;
constexpr uint8_t kBmktRspGeneralError        = 0xC1;

// BMKT error codes
[[maybe_unused]] constexpr int kBmktSuccess          = 0;
constexpr int kBmktFpSystemBusy                      = 102;
constexpr int kBmktOperationDenied                   = 103;
constexpr int kBmktOpTimeout                         = 113;
constexpr int kBmktSensorStimulusError               = 213;
constexpr int kBmktFeatureExtractFail                = 301;
[[maybe_unused]] constexpr int kBmktEnrollmentExists = 303;
constexpr int kBmktInvalidFpImage                    = 304;
constexpr int kBmktFpNoMatch                         = 404;
constexpr int kBmktFpDbFull                          = 501;
constexpr int kBmktFpDbEmpty                         = 502;
constexpr int kBmktFpDbNoRecord                      = 504;

struct BmktMsg {
    uint8_t seq = 0;
    uint8_t msgId = 0;
    uint8_t payloadLen = 0;
    uint8_t payload[256] = {};
};

struct BmktTemplateRecord {
    uint8_t fingerId = 0;
    uint8_t status = 0;
    std::string userId;
};

bool isSupportedSynapticsPid(uint16_t pid) {
    for (uint16_t p : kSynapticsPids) {
        if (p == pid) return true;
    }
    return false;
}

bool readSysfsStr(const std::string& path, std::string& out) {
    int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    char buf[128] = {};
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return false;
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' || buf[n - 1] == ' ')) --n;
    out.assign(buf, static_cast<size_t>(n));
    return true;
}

class SynapticsSensor {
public:
    ~SynapticsSensor() { closeDevice(); }

    bool ensureReady() {
        std::lock_guard<std::mutex> lk(mu_);
        return ensureReadyLocked();
    }

    std::string hwVersion() const {
        std::lock_guard<std::mutex> lk(mu_);
        return hwVersion_;
    }

    std::string fwVersion() const {
        std::lock_guard<std::mutex> lk(mu_);
        return fwVersion_;
    }

    std::string serialNumber() const {
        std::lock_guard<std::mutex> lk(mu_);
        return serialNumber_;
    }

    bool isPresent() const {
        std::lock_guard<std::mutex> lk(mu_);
        return initialized_;
    }

    // Query all templates stored in sensor flash
    bool listTemplates(std::vector<BmktTemplateRecord>& outTemplates) {
        std::lock_guard<std::mutex> lk(mu_);
        outTemplates.clear();
        if (!ensureReadyLocked()) return false;

        int rc = listTemplatesLocked(outTemplates);
        if (rc < 0) {
            LOGW("listTemplates failed (%d); attempting USB reopen...", rc);
            closeDeviceLocked();
            if (!ensureReadyLocked()) return false;
            outTemplates.clear();
            rc = listTemplatesLocked(outTemplates);
        }
        return rc >= 0;
    }

    // Delete a single template (fingerId, userId)
    bool deleteTemplate(uint8_t fingerId, const std::string& userId) {
        std::lock_guard<std::mutex> lk(mu_);
        if (!ensureReadyLocked()) return false;

        std::vector<uint8_t> payload;
        payload.reserve(1 + userId.size());
        payload.push_back(fingerId);
        payload.insert(payload.end(), userId.begin(), userId.end());

        bool deleted = false;
        int rc = runCmdLocked(
            kBmktCmdDelUserFp, payload.data(), payload.size(), nullptr, 15000,
            [&](const BmktMsg& m, bool& done) {
                if (m.msgId == kBmktRspDeleteProgress) {
                    LOGI("Delete progress: %u%%", m.payloadLen ? m.payload[0] : 0);
                } else if (m.msgId == kBmktRspDelUserFpOk) {
                    deleted = true;
                    done = true;
                } else if (m.msgId == kBmktRspDelUserFpFail) {
                    int err = parseErr16(m);
                    if (err == kBmktFpDbNoRecord || err == kBmktFpDbEmpty) {
                        LOGI("Template '%s' already absent from sensor (err=%d)", userId.c_str(), err);
                        deleted = true;
                    } else {
                        LOGE("Delete '%s' failed with BMKT error %d", userId.c_str(), err);
                    }
                    done = true;
                }
            });
        return rc == 0 && deleted;
    }

    // Enroll a template into sensor flash; invokes progressCb(doneSteps, totalSteps, retryHint)
    // Returns 0 on success, -ECANCELED on cancel, or positive BMKT error code / -EIO on failure.
    int enrollTemplate(const std::string& userId, uint8_t fingerId,
                       const std::shared_ptr<CancelToken>& cancel,
                       const std::function<void(int doneSteps, int totalSteps, bool retryHint)>& progressCb) {
        std::lock_guard<std::mutex> lk(mu_);
        if (!ensureReadyLocked()) return -ENODEV;

        constexpr int kTotalSteps = 8;
        int lastDoneSteps = 0;

        size_t uidLen = std::min(userId.size(), kBmktMaxUserIdLen);
        std::vector<uint8_t> payload(2 + uidLen, 0);
        payload[0] = 0; // backup options not supported on Prometheus
        payload[1] = fingerId;
        memcpy(payload.data() + 2, userId.data(), uidLen);

        int resultCode = -EIO;
        int rc = runCmdLocked(
            kBmktCmdEnrollUser, payload.data(), payload.size(), cancel, 120000,
            [&](const BmktMsg& m, bool& done) {
                switch (m.msgId) {
                    case kBmktRspEnrollReady:
                        LOGI("Sensor ready for enrollment ('%s')", userId.c_str());
                        break;
                    case kBmktRspCaptureComplete:
                        LOGD("Enroll image capture complete");
                        break;
                    case kBmktRspEnrollReport: {
                        int pct = m.payloadLen >= 1 ? m.payload[0] : 0;
                        int doneSteps = (pct * kTotalSteps + 99) / 100;
                        if (pct < 100 && doneSteps >= kTotalSteps) doneSteps = kTotalSteps - 1;
                        if (doneSteps > kTotalSteps - 1) doneSteps = kTotalSteps - 1;
                        LOGI("Enroll progress: %d%% (step %d/%d)", pct, doneSteps, kTotalSteps);
                        if (doneSteps <= lastDoneSteps) {
                            progressCb(lastDoneSteps, kTotalSteps, /*retryHint=*/true);
                        } else {
                            lastDoneSteps = doneSteps;
                            progressCb(lastDoneSteps, kTotalSteps, /*retryHint=*/false);
                        }
                        break;
                    }
                    case kBmktRspEnrollPaused:
                    case kBmktRspEnrollResumed:
                        break;
                    case kBmktRspEnrollOk:
                        LOGI("Enrollment succeeded for '%s'!", userId.c_str());
                        resultCode = 0;
                        done = true;
                        break;
                    case kBmktRspEnrollFail:
                        resultCode = parseErr16(m);
                        LOGW("Enrollment failed with BMKT err=%d", resultCode);
                        done = true;
                        break;
                    default:
                        LOGD("Enroll ignored msg 0x%02x", m.msgId);
                        break;
                }
            });

        if (rc == -ECANCELED) return -ECANCELED;
        if (rc < 0) {
            closeDeviceLocked();
            return rc;
        }
        return resultCode;
    }

    enum class IdentifyStatus {
        MATCHED,
        NO_MATCH,
        RETRY_IMAGE,
        DB_EMPTY,
        CANCELLED,
        HW_ERROR,
    };

    // Perform a single identify attempt (waits for finger press, returns result, waits for lift on non-match)
    IdentifyStatus identifyOnce(const std::shared_ptr<CancelToken>& cancel,
                                std::string& matchedUserId, uint8_t& matchedFingerId) {
        std::lock_guard<std::mutex> lk(mu_);
        matchedUserId.clear();
        matchedFingerId = 0;
        if (!ensureReadyLocked()) return IdentifyStatus::HW_ERROR;

        IdentifyStatus status = IdentifyStatus::HW_ERROR;
        bool waitLift = false;

        int rc = runCmdLocked(
            kBmktCmdIdUser, nullptr, 0, cancel, 0 /* infinite until finger or cancel */,
            [&](const BmktMsg& m, bool& done) {
                switch (m.msgId) {
                    case kBmktRspIdReady:
                        LOGD("Sensor waiting for finger (identify)");
                        break;
                    case kBmktRspCaptureComplete:
                        LOGD("Identify capture complete");
                        break;
                    case kBmktRspIdOk:
                        if (m.payloadLen >= 3) {
                            matchedFingerId = m.payload[2];
                            size_t ulen = std::min<size_t>(m.payloadLen - 3, kBmktMaxUserIdLen);
                            matchedUserId.assign(reinterpret_cast<const char*>(&m.payload[3]), ulen);
                            // Strip trailing NULs if any
                            while (!matchedUserId.empty() && matchedUserId.back() == '\0')
                                matchedUserId.pop_back();
                            LOGI("Identify MATCH: user='%s' finger=%u score=%u.%02u",
                                 matchedUserId.c_str(), matchedFingerId, m.payload[0], m.payload[1]);
                            status = IdentifyStatus::MATCHED;
                        }
                        done = true;
                        break;
                    case kBmktRspIdFail: {
                        int err = parseErr16(m);
                        if (err == kBmktFpNoMatch) {
                            LOGI("Identify: no match");
                            status = IdentifyStatus::NO_MATCH;
                            waitLift = fingerOnSensor_;
                        } else if (err == kBmktSensorStimulusError ||
                                   err == kBmktInvalidFpImage ||
                                   err == kBmktFeatureExtractFail) {
                            LOGI("Identify: retryable capture error %d", err);
                            status = IdentifyStatus::RETRY_IMAGE;
                            waitLift = fingerOnSensor_;
                        } else if (err == kBmktFpDbEmpty || err == kBmktFpDbNoRecord) {
                            LOGW("Identify: sensor template database empty (%d)", err);
                            status = IdentifyStatus::DB_EMPTY;
                        } else {
                            LOGE("Identify failed with BMKT err=%d", err);
                            status = IdentifyStatus::HW_ERROR;
                        }
                        done = true;
                        break;
                    }
                    default:
                        break;
                }
            });

        if (rc == -ECANCELED) return IdentifyStatus::CANCELLED;
        if (rc < 0) {
            LOGW("identifyOnce USB error (%d); closing device for recovery", rc);
            closeDeviceLocked();
            if (rc == -ENODEV || rc == -ESHUTDOWN || rc == -EPROTO) {
                usleep(200000);
                if (ensureReadyLocked()) {
                    return IdentifyStatus::RETRY_IMAGE;
                }
            }
            return IdentifyStatus::HW_ERROR;
        }

        // Brief finger-lift debounce after failed touch so resting finger doesn't burn all 5 lockout tries
        if (waitLift && (!cancel || !cancel->cancelled.load())) {
            waitFingerLiftOrDelayLocked(cancel, 450);
        }
        return status;
    }

private:
    static int parseErr16(const BmktMsg& m) {
        if (m.payloadLen < 2) return -1;
        return (static_cast<int>(m.payload[0]) << 8) | m.payload[1];
    }

    uint8_t nextSeqLocked(bool updateCmdSeq) {
        uint8_t next = static_cast<uint8_t>((lastSeq_ + 1) & 0xFF);
        if (next == 0) next = 1;
        lastSeq_ = next;
        if (updateCmdSeq) cmdSeq_ = next;
        return next;
    }

    void closeDevice() {
        std::lock_guard<std::mutex> lk(mu_);
        closeDeviceLocked();
    }

    void closeDeviceLocked() {
        if (fd_ >= 0) {
            int iface = 0;
            ioctl(fd_, USBDEVFS_RELEASEINTERFACE, &iface);
            close(fd_);
            fd_ = -1;
        }
        initialized_ = false;
        fingerOnSensor_ = false;
    }

    bool findSynapticsUsb(std::string& devNodeOut, uint16_t& pidOut) {
        DIR* dir = opendir("/sys/bus/usb/devices");
        if (!dir) return false;

        bool found = false;
        struct dirent* ent = nullptr;
        while ((ent = readdir(dir)) != nullptr) {
            if (ent->d_name[0] == '.') continue;
            std::string base = std::string("/sys/bus/usb/devices/") + ent->d_name;
            std::string vidStr, pidStr, busStr, devStr;
            if (!readSysfsStr(base + "/idVendor", vidStr)) continue;
            if (!readSysfsStr(base + "/idProduct", pidStr)) continue;

            unsigned long vid = strtoul(vidStr.c_str(), nullptr, 16);
            unsigned long pid = strtoul(pidStr.c_str(), nullptr, 16);
            if (vid != kSynapticsVid) continue;

            if (!isSupportedSynapticsPid(static_cast<uint16_t>(pid))) {
                LOGI("Found Synaptics USB device %04lx:%04lx (not in Prometheus table, skipping)",
                     vid, pid);
                continue;
            }
            if (!readSysfsStr(base + "/busnum", busStr) ||
                !readSysfsStr(base + "/devnum", devStr)) {
                continue;
            }
            int bus = atoi(busStr.c_str());
            int dev = atoi(devStr.c_str());
            char pathBuf[64];
            snprintf(pathBuf, sizeof(pathBuf), "/dev/bus/usb/%03d/%03d", bus, dev);
            devNodeOut = pathBuf;
            pidOut = static_cast<uint16_t>(pid);
            LOGI("Discovered Synaptics Prometheus sensor %04lx:%04lx at %s (%s)",
                 vid, pid, pathBuf, ent->d_name);
            found = true;
            break;
        }
        closedir(dir);
        if (!found && !loggedAllUsb_) {
            loggedAllUsb_ = true;
            DIR* d2 = opendir("/sys/bus/usb/devices");
            if (d2) {
                struct dirent* e2 = nullptr;
                while ((e2 = readdir(d2)) != nullptr) {
                    if (e2->d_name[0] == '.') continue;
                    std::string b = std::string("/sys/bus/usb/devices/") + e2->d_name;
                    std::string v, p, pr;
                    if (readSysfsStr(b + "/idVendor", v) && readSysfsStr(b + "/idProduct", p)) {
                        readSysfsStr(b + "/product", pr);
                        LOGI("USB device %s: %s:%s (%s)", e2->d_name, v.c_str(), p.c_str(), pr.c_str());
                    }
                }
                closedir(d2);
            }
        }
        return found;
    }

    int usbBulkLocked(uint8_t ep, void* data, size_t len, unsigned int timeoutMs) {
        struct usbdevfs_bulktransfer bt {};
        bt.ep = ep;
        bt.len = static_cast<unsigned int>(len);
        bt.timeout = timeoutMs;
        bt.data = data;
        int rc;
        do {
            rc = ioctl(fd_, USBDEVFS_BULK, &bt);
        } while (rc < 0 && errno == EINTR);
        if (rc < 0) return -errno;
        return rc;
    }

    bool sendAceCmdLocked(uint8_t msgId, uint8_t seq, const uint8_t* payload, size_t payloadLen) {
        if (payloadLen > 250) return false;
        uint8_t buf[260];
        buf[0] = kSensorCmdAceCommand;
        buf[1] = kBmktHeaderId;
        buf[2] = seq;
        buf[3] = msgId;
        buf[4] = static_cast<uint8_t>(payloadLen);
        if (payloadLen > 0 && payload) {
            memcpy(&buf[5], payload, payloadLen);
        }
        size_t total = 5 + payloadLen;
        int rc = usbBulkLocked(kUsbEpRequest, buf, total, 1000);
        if (rc != static_cast<int>(total)) {
            LOGE("sendAceCmd(0x%02x) bulk OUT failed: rc=%d (expected %zu)", msgId, rc, total);
            return false;
        }
        return true;
    }

    int readAceRespLocked(BmktMsg& out, unsigned int timeoutMs = 5000) {
        uint8_t buf[kMaxTransferLen] = {};
        int n = usbBulkLocked(kUsbEpReply, buf, sizeof(buf), timeoutMs);
        if (n < 0) {
            LOGE("readAceResp bulk IN failed: %d (%s)", n, strerror(-n));
            return n;
        }
        // Strip 2-byte VCSFW reply header
        if (n < 6) {
            LOGE("readAceResp too short: %d bytes", n);
            return -EPROTO;
        }
        const uint8_t* m = buf + 2;
        int mlen = n - 2;
        if (m[0] != kBmktHeaderId) {
            LOGE("readAceResp bad BMKT header: 0x%02x (raw: %02x %02x %02x %02x %02x %02x)",
                 m[0], buf[0], buf[1], buf[2], buf[3], buf[4], buf[5]);
            return -EPROTO;
        }
        out.seq = m[1];
        out.msgId = m[2];
        out.payloadLen = m[3];
        if (out.payloadLen > mlen - 4) {
            LOGE("readAceResp truncated payload: need %u have %d", out.payloadLen, mlen - 4);
            return -EPROTO;
        }
        if (out.payloadLen > 0) {
            memcpy(out.payload, m + 4, out.payloadLen);
        }
        return 0;
    }

    // Wait for USB interrupt EP 0x83 reporting USB_ASYNC_MESSAGE_PENDING (0x04),
    // multiplexed with optional cancellation eventfd.
    // Returns 0 when async message is pending, -ECANCELED if cancelled, -ETIMEDOUT or -errno on error.
    int waitInterruptAsyncLocked(const std::shared_ptr<CancelToken>& cancel, int64_t deadlineMs) {
        uint8_t intBuf[kUsbIntDataSize] = {};

        while (true) {
            if (cancel && cancel->cancelled.load()) return -ECANCELED;

            struct usbdevfs_urb urb {};
            urb.type = USBDEVFS_URB_TYPE_INTERRUPT;
            urb.endpoint = kUsbEpInterrupt;
            urb.buffer = intBuf;
            urb.buffer_length = sizeof(intBuf);
            urb.usercontext = &urb;

            int rc;
            do {
                rc = ioctl(fd_, USBDEVFS_SUBMITURB, &urb);
            } while (rc < 0 && errno == EINTR);
            if (rc < 0) {
                LOGE("USBDEVFS_SUBMITURB(int) failed: %s", strerror(errno));
                return -errno;
            }

            bool urbReaped = false;
            int waitResult = 0;

            while (!urbReaped) {
                int pollTimeout = -1;
                if (deadlineMs > 0) {
                    int64_t rem = deadlineMs - boottimeMs();
                    if (rem <= 0) {
                        waitResult = -ETIMEDOUT;
                        break;
                    }
                    pollTimeout = static_cast<int>(std::min<int64_t>(rem, 60000));
                }

                struct pollfd pfds[2] = {};
                nfds_t nfds = 1;
                pfds[0].fd = fd_;
                pfds[0].events = POLLOUT; // usbfs signals completed URB via POLLOUT
                if (cancel && cancel->efd >= 0) {
                    pfds[1].fd = cancel->efd;
                    pfds[1].events = POLLIN;
                    nfds = 2;
                }

                int prc = poll(pfds, nfds, pollTimeout);
                if (prc < 0) {
                    if (errno == EINTR) continue;
                    waitResult = -errno;
                    break;
                }
                if (prc == 0) {
                    continue;
                }

                if (nfds == 2 && (pfds[1].revents & POLLIN)) {
                    waitResult = -ECANCELED;
                    break;
                }

                if (pfds[0].revents & (POLLERR | POLLHUP | POLLNVAL)) {
                    waitResult = -ENODEV;
                    break;
                }

                if (pfds[0].revents & POLLOUT) {
                    struct usbdevfs_urb* reaped = nullptr;
                    if (ioctl(fd_, USBDEVFS_REAPURBNDELAY, &reaped) == 0 && reaped) {
                        urbReaped = true;
                        if (reaped->status != 0) {
                            LOGW("Interrupt URB completed with status %d", reaped->status);
                            waitResult = reaped->status < 0 ? reaped->status : -EIO;
                        } else if (reaped->actual_length >= 1 &&
                                   (intBuf[0] & kUsbAsyncMsgPending)) {
                            return 0; // Async BMKT response ready!
                        }
                        // Else non-async interrupt packet: re-submit URB in outer loop
                    } else if (errno != EAGAIN) {
                        waitResult = -errno;
                        break;
                    }
                }
            }

            if (!urbReaped) {
                ioctl(fd_, USBDEVFS_DISCARDURB, &urb);
                // Reap discarded URB so kernel never touches stack memory after return!
                for (int tries = 0; tries < 20; ++tries) {
                    struct usbdevfs_urb* reaped = nullptr;
                    if (ioctl(fd_, USBDEVFS_REAPURBNDELAY, &reaped) == 0) {
                        urbReaped = true;
                        break;
                    }
                    if (errno == ENODEV || errno == EBADF) break;
                    usleep(5000);
                }
                return waitResult;
            }
            if (waitResult != 0) return waitResult;
        }
    }

    void sendCancelAndDrainLocked() {
        uint8_t cseq = nextSeqLocked(/*updateCmdSeq=*/false);
        LOGD("Sending BMKT_CMD_CANCEL_OP (seq=%u)", cseq);
        if (!sendAceCmdLocked(kBmktCmdCancelOp, cseq, nullptr, 0)) return;

        // Read direct reply + any trailing async cancel ack
        for (int i = 0; i < 3; ++i) {
            BmktMsg m;
            int rc = readAceRespLocked(m, 1000);
            if (rc != 0) break;
            LOGD("Cancel drain msg=0x%02x seq=%u", m.msgId, m.seq);
            if (m.msgId == kBmktRspCancelOpOk || m.msgId == kBmktRspCancelOpFail ||
                m.msgId == kBmktRspEnrollFail || m.msgId == kBmktRspIdFail) {
                break;
            }
            // Check if another async message is pending quickly
            int64_t dl = boottimeMs() + 300;
            if (waitInterruptAsyncLocked(nullptr, dl) != 0) break;
            uint8_t asyncCmd = kSensorCmdAsyncMsgRead;
            if (usbBulkLocked(kUsbEpRequest, &asyncCmd, 1, 500) != 1) break;
        }
    }

    void waitFingerLiftOrDelayLocked(const std::shared_ptr<CancelToken>& cancel, int ms) {
        int64_t deadline = boottimeMs() + ms;
        while (boottimeMs() < deadline) {
            if (cancel && cancel->cancelled.load()) return;
            struct pollfd pfd {};
            int rem = static_cast<int>(deadline - boottimeMs());
            if (rem <= 0) break;
            if (cancel && cancel->efd >= 0) {
                pfd.fd = cancel->efd;
                pfd.events = POLLIN;
                int rc = poll(&pfd, 1, rem);
                if (rc > 0) return;
            } else {
                usleep(static_cast<useconds_t>(std::min(rem, 50) * 1000));
            }
        }
    }

    // Core BMKT command state machine (matching libfprint drivers/synaptics/synaptics.c)
    int runCmdLocked(uint8_t msgId, const uint8_t* payload, size_t payloadLen,
                     const std::shared_ptr<CancelToken>& cancel, int timeoutMs,
                     const std::function<void(const BmktMsg&, bool& done)>& handler) {
        if (cancel && cancel->cancelled.load()) return -ECANCELED;

        uint8_t seq = nextSeqLocked(/*updateCmdSeq=*/true);
        if (!sendAceCmdLocked(msgId, seq, payload, payloadLen)) return -EIO;

        int64_t deadline = timeoutMs > 0 ? (boottimeMs() + timeoutMs) : 0;

        while (true) {
            BmktMsg msg;
            int rc = readAceRespLocked(msg, 5000);
            if (rc != 0) return rc;

            if (msg.msgId == kBmktEvtFingerReport) {
                if (msg.payloadLen >= 1) {
                    fingerOnSensor_ = (msg.payload[0] == 0x01);
                    LOGD("Finger report: %s", fingerOnSensor_ ? "ON" : "OFF");
                }
            } else if (msg.msgId == kBmktRspCancelOpOk) {
                LOGI("Sensor confirmed BMKT_RSP_CANCEL_OP_OK");
                return -ECANCELED;
            } else if (msg.msgId == kBmktRspCancelOpFail) {
                LOGW("Sensor returned BMKT_RSP_CANCEL_OP_FAIL");
                return -EPROTO;
            } else if (msg.seq == 0) {
                if (msg.msgId == kBmktRspGeneralError) {
                    int err = parseErr16(msg);
                    LOGE("Sensor general error %d", err);
                    return -EPROTO;
                }
                LOGD("Ignoring seq=0 msg 0x%02x", msg.msgId);
            } else {
                bool done = false;
                if (handler) handler(msg, done);
                if (done) return 0;
            }

            // Wait for next async message interrupt
            int wrc = waitInterruptAsyncLocked(cancel, deadline);
            if (wrc == -ECANCELED) {
                sendCancelAndDrainLocked();
                return -ECANCELED;
            }
            if (wrc != 0) {
                if (wrc == -ETIMEDOUT) sendCancelAndDrainLocked();
                return wrc;
            }

            uint8_t asyncCmd = kSensorCmdAsyncMsgRead;
            int brc = usbBulkLocked(kUsbEpRequest, &asyncCmd, 1, 1000);
            if (brc != 1) {
                LOGE("SENSOR_CMD_ASYNCMSG_READ bulk OUT failed: %d", brc);
                return brc < 0 ? brc : -EIO;
            }
        }
    }

    int listTemplatesLocked(std::vector<BmktTemplateRecord>& out) {
        bool complete = false;
        bool needNext = false;
        int queryErr = 0;

        auto parseRecords = [&](const BmktMsg& m, bool& done) {
            if (m.msgId == kBmktRspQueryFail) {
                int err = parseErr16(m);
                if (err == kBmktFpDbEmpty || err == kBmktFpDbNoRecord) {
                    complete = true;
                } else {
                    queryErr = err;
                }
                done = true;
            } else if (m.msgId == kBmktRspQueryRespComplete) {
                complete = true;
                done = true;
            } else if (m.msgId == kBmktRspTemplateRecords) {
                if (m.payloadLen >= 2) {
                    uint8_t totalMsgs = m.payload[0];
                    uint8_t seqNum = m.payload[1];
                    size_t off = 2;
                    while (off < m.payloadLen) {
                        uint8_t recLen = m.payload[off++];
                        if (recLen < 2) break;
                        size_t uidLen = recLen - 2;
                        if (off + 2 + uidLen > m.payloadLen) break;
                        BmktTemplateRecord rec;
                        rec.status = m.payload[off++];
                        rec.fingerId = m.payload[off++];
                        rec.userId.assign(reinterpret_cast<const char*>(&m.payload[off]), uidLen);
                        off += uidLen;
                        while (!rec.userId.empty() && rec.userId.back() == '\0')
                            rec.userId.pop_back();
                        out.push_back(std::move(rec));
                    }
                    needNext = (seqNum < totalMsgs);
                    if (!needNext) complete = true;
                }
                done = true;
            }
        };

        int rc = runCmdLocked(kBmktCmdGetTemplateRecords, nullptr, 0, nullptr, 5000, parseRecords);
        if (rc != 0) return rc;

        // Fetch follow-up chunks if sensor split across multiple query responses
        for (int chunk = 0; chunk < 16 && needNext && !complete && queryErr == 0; ++chunk) {
            needNext = false;
            rc = runCmdLocked(kBmktCmdGetNextQueryResp, nullptr, 0, nullptr, 5000, parseRecords);
            if (rc != 0) return rc;
        }
        return queryErr == 0 ? 0 : -EIO;
    }

    bool queryVersionLocked() {
        for (int attempt = 0; attempt < 2; ++attempt) {
            uint8_t cmd = kSensorCmdGetVersion;
            if (usbBulkLocked(kUsbEpRequest, &cmd, 1, 1000) != 1) {
                LOGE("SENSOR_CMD_GET_VERSION OUT failed");
                return false;
            }
            uint8_t rep[40] = {};
            int n = usbBulkLocked(kUsbEpReply, rep, sizeof(rep), 1000);
            if (n < 2) {
                LOGE("SENSOR_CMD_GET_VERSION IN short (%d)", n);
                return false;
            }
            uint16_t status = static_cast<uint16_t>(rep[0] | (rep[1] << 8));
            if (status != 0) {
                LOGW("SENSOR_CMD_GET_VERSION status=%u (attempt %d)", status, attempt);
                continue;
            }
            if (n >= 28) {
                uint32_t buildNum = static_cast<uint32_t>(rep[6]) |
                                    (static_cast<uint32_t>(rep[7]) << 8) |
                                    (static_cast<uint32_t>(rep[8]) << 16) |
                                    (static_cast<uint32_t>(rep[9]) << 24);
                uint8_t maj = rep[10];
                uint8_t min = rep[11];
                uint8_t patch = rep[17];
                char fw[64], sn[32];
                snprintf(fw, sizeof(fw), "%u.%u.%u-b%u", maj, min, patch, buildNum);
                snprintf(sn, sizeof(sn), "%02x%02x%02x%02x%02x%02x",
                         rep[18], rep[19], rep[20], rep[21], rep[22], rep[23]);
                fwVersion_ = fw;
                serialNumber_ = sn;
                LOGI("Synaptics Prometheus FW=%s serial=%s target=%u product=%u",
                     fwVersion_.c_str(), serialNumber_.c_str(), rep[12], rep[13]);
            }
            return true;
        }
        return false;
    }

    bool ensureReadyLocked() {
        if (initialized_ && fd_ >= 0) return true;
        closeDeviceLocked();

        std::string devNode;
        uint16_t pid = 0;
        if (!findSynapticsUsb(devNode, pid)) {
            LOGW("No supported Synaptics Prometheus USB fingerprint sensor found");
            return false;
        }

        char hwBuf[48];
        snprintf(hwBuf, sizeof(hwBuf), "synaptics-prometheus-%04x:%04x", kSynapticsVid, pid);
        hwVersion_ = hwBuf;

        fd_ = open(devNode.c_str(), O_RDWR | O_CLOEXEC);
        if (fd_ < 0) {
            LOGE("Failed opening %s: %s", devNode.c_str(), strerror(errno));
            return false;
        }

        // Detach any kernel driver attached to interface 0
        struct usbdevfs_ioctl dis {};
        dis.ifno = 0;
        dis.ioctl_code = USBDEVFS_DISCONNECT;
        dis.data = nullptr;
        ioctl(fd_, USBDEVFS_IOCTL, &dis);

        // One-time clean USB reset on initial probe (matches libfprint dev_probe)
        if (!didInitialReset_) {
            didInitialReset_ = true;
            if (ioctl(fd_, USBDEVFS_RESET, nullptr) < 0) {
                LOGW("USBDEVFS_RESET warning: %s", strerror(errno));
            }
            usleep(100000);
        }

        int iface = 0;
        if (ioctl(fd_, USBDEVFS_CLAIMINTERFACE, &iface) < 0) {
            LOGE("USBDEVFS_CLAIMINTERFACE(0) failed: %s", strerror(errno));
            closeDeviceLocked();
            return false;
        }

        if (!queryVersionLocked()) {
            LOGE("Synaptics version probe failed");
            closeDeviceLocked();
            return false;
        }

        // Initialize BMKT engine (BMKT_OPERATION_DENIED means already initialized -> OK!)
        bool initOk = false;
        bool wasBusy = false;
        for (int attempt = 0; attempt < 2 && !initOk; ++attempt) {
            wasBusy = false;
            int rc = runCmdLocked(
                kBmktCmdFpsInit, nullptr, 0, nullptr, 5000,
                [&](const BmktMsg& m, bool& done) {
                    if (m.msgId == kBmktRspFpsInitOk) {
                        initOk = true;
                        done = true;
                    } else if (m.msgId == kBmktRspFpsInitFail) {
                        int err = parseErr16(m);
                        if (err == kBmktOperationDenied) {
                            LOGI("BMKT sensor already initialized (err=103) -> OK");
                            initOk = true;
                        } else if (err == kBmktFpSystemBusy) {
                            LOGW("BMKT sensor busy during init; cancelling...");
                            wasBusy = true;
                        } else {
                            LOGE("BMKT_CMD_FPS_INIT failed with err=%d", err);
                        }
                        done = true;
                    }
                });
            if (rc != 0) break;
            if (wasBusy) sendCancelAndDrainLocked();
        }

        if (!initOk) {
            closeDeviceLocked();
            return false;
        }

        initialized_ = true;
        // Log DB capacity once for diagnostics
        runCmdLocked(kBmktCmdGetDbCapacity, nullptr, 0, nullptr, 2000,
                     [](const BmktMsg& m, bool& done) {
                         if (m.msgId == kBmktRspDbCapacity && m.payloadLen >= 2) {
                             LOGI("Synaptics flash capacity: total=%u empty=%u",
                                  m.payload[0], m.payload[1]);
                         }
                         done = true;
                     });
        return true;
    }

    mutable std::mutex mu_;
    int fd_ = -1;
    bool initialized_ = false;
    bool didInitialReset_ = false;
    bool fingerOnSensor_ = false;
    bool loggedAllUsb_ = false;
    uint8_t lastSeq_ = 0;
    uint8_t cmdSeq_ = 0;
    std::string hwVersion_ = "synaptics-prometheus-06cb";
    std::string fwVersion_ = "unknown";
    std::string serialNumber_ = "000000000000";
};

SynapticsSensor g_sensor;

// =============================================================================
// Per-User Persistent State (/data/vendor/x13s_fp/user_<id>.txt)
// =============================================================================
constexpr const char* kStateDir = "/data/vendor/x13s_fp";

struct UserFpState {
    int64_t authenticatorId = 0;
    int64_t gatekeeperSid = 0;
    std::set<int32_t> enrollmentIds;

    static std::string statePath(int32_t userId) {
        char buf[128];
        snprintf(buf, sizeof(buf), "%s/user_%d.txt", kStateDir, userId);
        return buf;
    }

    void load(int32_t userId) {
        authenticatorId = 0;
        gatekeeperSid = 0;
        enrollmentIds.clear();

        FILE* f = fopen(statePath(userId).c_str(), "r");
        if (!f) return;
        char line[512];
        while (fgets(line, sizeof(line), f)) {
            if (strncmp(line, "authenticator_id=", 17) == 0) {
                authenticatorId = strtoll(line + 17, nullptr, 10);
            } else if (strncmp(line, "gatekeeper_sid=", 15) == 0) {
                gatekeeperSid = strtoll(line + 15, nullptr, 10);
            } else if (strncmp(line, "enrollments=", 12) == 0) {
                char* p = line + 12;
                while (*p) {
                    char* end = nullptr;
                    long v = strtol(p, &end, 10);
                    if (end == p) break;
                    if (v > 0) enrollmentIds.insert(static_cast<int32_t>(v));
                    p = end;
                    while (*p == ',' || *p == ' ') ++p;
                }
            }
        }
        fclose(f);
    }

    void save(int32_t userId) const {
        mkdir(kStateDir, 0770);
        std::string path = statePath(userId);
        std::string tmp = path + ".tmp";
        FILE* f = fopen(tmp.c_str(), "w");
        if (!f) {
            LOGW("Failed writing %s: %s", tmp.c_str(), strerror(errno));
            return;
        }
        fprintf(f, "authenticator_id=%lld\n", static_cast<long long>(authenticatorId));
        fprintf(f, "gatekeeper_sid=%lld\n", static_cast<long long>(gatekeeperSid));
        fprintf(f, "enrollments=");
        bool first = true;
        for (int32_t id : enrollmentIds) {
            fprintf(f, "%s%d", first ? "" : ",", id);
            first = false;
        }
        fprintf(f, "\n");
        fflush(f);
        fsync(fileno(f));
        fclose(f);
        rename(tmp.c_str(), path.c_str());
    }
};

std::string makeBmktUserId(int32_t androidUserId, int32_t enrollmentId) {
    char buf[64];
    snprintf(buf, sizeof(buf), "gbos_u%d_e%d", androidUserId, enrollmentId);
    return buf;
}

bool parseBmktUserId(const std::string& bmktId, int32_t& outUserId, int32_t& outEnrollId) {
    int u = -1, e = -1;
    char extra = 0;
    if (sscanf(bmktId.c_str(), "gbos_u%d_e%d%c", &u, &e, &extra) == 2 && u >= 0 && e > 0) {
        outUserId = u;
        outEnrollId = e;
        return true;
    }
    return false;
}

// =============================================================================
// ISession V5 Implementation
// =============================================================================
class FpSession {
public:
    FpSession(int32_t sensorId, int32_t userId, AIBinder* cbBinder)
        : sensorId_(sensorId), userId_(userId), cb_(cbBinder) {
        state_.load(userId_);
        worker_ = std::thread([this]() { workerLoop(); });
        LOGI("Session created: sensorId=%d userId=%d", sensorId_, userId_);
    }

    ~FpSession() {
        stopWorker();
        LOGI("Session destroyed: sensorId=%d userId=%d", sensorId_, userId_);
    }

    void enqueue(std::function<void()> fn) {
        std::lock_guard<std::mutex> lk(qMu_);
        if (stopping_) return;
        queue_.push(std::move(fn));
        qCv_.notify_one();
    }

    void generateChallenge() {
        enqueue([this]() {
            int64_t ch = randomNonZeroInt64();
            activeChallenges_.insert(ch);
            LOGI("generateChallenge(user=%d) -> %lld", userId_, static_cast<long long>(ch));
            cb_.onChallengeGenerated(ch);
        });
    }

    void revokeChallenge(int64_t ch) {
        enqueue([this, ch]() {
            activeChallenges_.erase(ch);
            LOGI("revokeChallenge(user=%d, %lld)", userId_, static_cast<long long>(ch));
            cb_.onChallengeRevoked(ch);
        });
    }

    std::shared_ptr<CancelToken> enroll(const HardwareAuthToken& hat) {
        auto tok = std::make_shared<CancelToken>();
        setActiveCancel(tok);
        enqueue([this, hat, tok]() {
            if (tok->cancelled.load()) {
                cb_.onError(FpError::CANCELED, 0);
                clearActiveCancel(tok);
                return;
            }
            if (hat.challenge == 0 || activeChallenges_.count(hat.challenge) == 0) {
                LOGW("enroll: challenge %lld not in activeChallenges (count=%zu)",
                     static_cast<long long>(hat.challenge), activeChallenges_.size());
                cb_.onError(FpError::UNABLE_TO_PROCESS, 0);
                clearActiveCancel(tok);
                return;
            }

            // Sync with hardware flash first so we pick an unused enrollmentId
            syncStateFromSensor();
            int32_t newId = 1;
            while (state_.enrollmentIds.count(newId)) ++newId;
            std::string bmktUid = makeBmktUserId(userId_, newId);

            LOGI("Starting enrollment: user=%d enrollId=%d bmktUid='%s' sid=%lld",
                 userId_, newId, bmktUid.c_str(), static_cast<long long>(hat.userId));

            int rc = g_sensor.enrollTemplate(
                bmktUid, /*fingerId=*/1, tok,
                [this, newId](int doneSteps, int totalSteps, bool retryHint) {
                    if (retryHint) {
                        cb_.onAcquired(AcquiredInfo::PARTIAL, 0);
                    } else {
                        cb_.onAcquired(AcquiredInfo::GOOD, 0);
                        int rem = std::max(1, totalSteps - doneSteps);
                        cb_.onEnrollmentProgress(newId, rem);
                    }
                });

            if (rc == 0) {
                state_.enrollmentIds.insert(newId);
                if (hat.userId != 0) state_.gatekeeperSid = hat.userId;
                state_.authenticatorId = randomNonZeroInt64();
                state_.save(userId_);
                cb_.onAcquired(AcquiredInfo::GOOD, 0);
                cb_.onEnrollmentProgress(newId, 0);
                LOGI("Enrollment complete: user=%d enrollId=%d authId=%lld",
                     userId_, newId, static_cast<long long>(state_.authenticatorId));
            } else if (rc == -ECANCELED || tok->cancelled.load()) {
                cb_.onError(FpError::CANCELED, 0);
            } else if (rc == kBmktFpDbFull) {
                cb_.onError(FpError::NO_SPACE, 0);
            } else if (rc == kBmktOpTimeout) {
                cb_.onError(FpError::TIMEOUT, 0);
            } else if (rc == -ENODEV) {
                cb_.onError(FpError::HW_UNAVAILABLE, 0);
            } else {
                cb_.onError(FpError::UNABLE_TO_PROCESS, rc > 0 ? rc : 0);
            }
            clearActiveCancel(tok);
        });
        return tok;
    }

    std::shared_ptr<CancelToken> authenticate(int64_t operationId) {
        auto tok = std::make_shared<CancelToken>();
        setActiveCancel(tok);
        enqueue([this, operationId, tok]() {
            if (tok->cancelled.load()) {
                cb_.onError(FpError::CANCELED, 0);
                clearActiveCancel(tok);
                return;
            }
            if (checkAndNotifyLockout()) {
                clearActiveCancel(tok);
                return;
            }

            syncStateFromSensor();
            if (state_.enrollmentIds.empty()) {
                LOGW("authenticate(user=%d): no enrollments present", userId_);
                cb_.onError(FpError::UNABLE_TO_PROCESS, 0);
                clearActiveCancel(tok);
                return;
            }

            LOGI("authenticate started: user=%d opId=%lld enrolled=%zu",
                 userId_, static_cast<long long>(operationId), state_.enrollmentIds.size());

            while (!tok->cancelled.load()) {
                if (checkAndNotifyLockout()) break;

                std::string matchedUid;
                uint8_t matchedFinger = 0;
                auto res = g_sensor.identifyOnce(tok, matchedUid, matchedFinger);

                if (res == SynapticsSensor::IdentifyStatus::CANCELLED || tok->cancelled.load()) {
                    cb_.onError(FpError::CANCELED, 0);
                    break;
                }
                if (res == SynapticsSensor::IdentifyStatus::RETRY_IMAGE) {
                    cb_.onAcquired(AcquiredInfo::INSUFFICIENT, 0);
                    continue;
                }
                if (res == SynapticsSensor::IdentifyStatus::DB_EMPTY) {
                    cb_.onError(FpError::UNABLE_TO_PROCESS, 0);
                    break;
                }
                if (res == SynapticsSensor::IdentifyStatus::HW_ERROR) {
                    cb_.onError(FpError::HW_UNAVAILABLE, 0);
                    break;
                }
                if (res == SynapticsSensor::IdentifyStatus::MATCHED) {
                    int32_t mUser = -1, mEnroll = -1;
                    if (parseBmktUserId(matchedUid, mUser, mEnroll) && mUser == userId_) {
                        failedAttempts_ = 0;
                        lockoutUntilMs_ = 0;
                        cb_.onAcquired(AcquiredInfo::GOOD, 0);

                        HardwareAuthToken hat;
                        hat.challenge = operationId;
                        hat.userId = state_.gatekeeperSid ? state_.gatekeeperSid : userId_;
                        hat.authenticatorId = state_.authenticatorId ? state_.authenticatorId : 1;
                        hat.authenticatorType = kHwAuthTypeFingerprint;
                        hat.timestampMs = boottimeMs();
                        hat.mac.assign(32, 0); // matches crosfp non-TEE default MAC

                        LOGI("Authentication SUCCEEDED: user=%d enrollId=%d", userId_, mEnroll);
                        cb_.onAuthenticationSucceeded(mEnroll, hat);
                        break;
                    }
                    LOGW("Matched template '%s' belongs to another user/OS; treating as no-match",
                         matchedUid.c_str());
                }

                // NO_MATCH or foreign template
                cb_.onAcquired(AcquiredInfo::GOOD, 0);
                cb_.onAuthenticationFailed();
                ++failedAttempts_;
                if (failedAttempts_ >= kPermanentLockoutThreshold) {
                    permanentLockout_ = true;
                    cb_.onLockoutPermanent();
                    break;
                } else if (failedAttempts_ % kTimedLockoutThreshold == 0) {
                    lockoutUntilMs_ = boottimeMs() + kTimedLockoutDurationMs;
                    cb_.onLockoutTimed(kTimedLockoutDurationMs);
                    break;
                }
            }
            clearActiveCancel(tok);
        });
        return tok;
    }

    std::shared_ptr<CancelToken> detectInteraction() {
        auto tok = std::make_shared<CancelToken>();
        setActiveCancel(tok);
        enqueue([this, tok]() {
            // Wait until cancelled (supportsDetectInteraction is false in SensorProps)
            if (tok->efd >= 0 && !tok->cancelled.load()) {
                struct pollfd pfd { .fd = tok->efd, .events = POLLIN, .revents = 0 };
                poll(&pfd, 1, -1);
            }
            cb_.onError(FpError::CANCELED, 0);
            clearActiveCancel(tok);
        });
        return tok;
    }

    void enumerateEnrollments() {
        enqueue([this]() {
            syncStateFromSensor();
            std::vector<int32_t> ids(state_.enrollmentIds.begin(), state_.enrollmentIds.end());
            LOGI("enumerateEnrollments(user=%d) -> %zu templates", userId_, ids.size());
            cb_.onEnrollmentsEnumerated(ids);
        });
    }

    void removeEnrollments(std::vector<int32_t> ids) {
        enqueue([this, ids = std::move(ids)]() {
            std::vector<int32_t> removed;
            for (int32_t id : ids) {
                std::string bmktUid = makeBmktUserId(userId_, id);
                if (g_sensor.deleteTemplate(/*fingerId=*/1, bmktUid)) {
                    state_.enrollmentIds.erase(id);
                    removed.push_back(id);
                } else {
                    LOGW("removeEnrollments: failed deleting '%s'", bmktUid.c_str());
                }
            }
            if (state_.enrollmentIds.empty()) state_.authenticatorId = 0;
            state_.save(userId_);
            LOGI("removeEnrollments(user=%d): removed %zu/%zu", userId_, removed.size(), ids.size());
            cb_.onEnrollmentsRemoved(removed);
        });
    }

    void getAuthenticatorId() {
        enqueue([this]() {
            syncStateFromSensor();
            if (state_.enrollmentIds.empty()) {
                state_.authenticatorId = 0;
            } else if (state_.authenticatorId == 0) {
                state_.authenticatorId = randomNonZeroInt64();
                state_.save(userId_);
            }
            cb_.onAuthenticatorIdRetrieved(state_.authenticatorId);
        });
    }

    void invalidateAuthenticatorId() {
        enqueue([this]() {
            syncStateFromSensor();
            state_.authenticatorId = state_.enrollmentIds.empty() ? 0 : randomNonZeroInt64();
            state_.save(userId_);
            cb_.onAuthenticatorIdInvalidated(state_.authenticatorId);
        });
    }

    void resetLockout(const HardwareAuthToken& /*hat*/) {
        enqueue([this]() {
            failedAttempts_ = 0;
            lockoutUntilMs_ = 0;
            permanentLockout_ = false;
            LOGI("resetLockout(user=%d)", userId_);
            cb_.onLockoutCleared();
        });
    }

    void closeSession() {
        cancelCurrentOp();
        enqueue([this]() {
            LOGI("closeSession(user=%d) -> onSessionClosed", userId_);
            cb_.onSessionClosed();
        });
    }

private:
    static constexpr int kTimedLockoutThreshold = 5;
    static constexpr int kPermanentLockoutThreshold = 20;
    static constexpr int64_t kTimedLockoutDurationMs = 30000;

    bool checkAndNotifyLockout() {
        if (permanentLockout_) {
            cb_.onLockoutPermanent();
            return true;
        }
        int64_t now = boottimeMs();
        if (lockoutUntilMs_ > now) {
            cb_.onLockoutTimed(lockoutUntilMs_ - now);
            return true;
        }
        if (lockoutUntilMs_ > 0 && now >= lockoutUntilMs_) {
            lockoutUntilMs_ = 0;
            cb_.onLockoutCleared();
        }
        return false;
    }

    void syncStateFromSensor() {
        std::vector<BmktTemplateRecord> hwRecs;
        if (!g_sensor.listTemplates(hwRecs)) return;

        std::set<int32_t> hwForUser;
        for (const auto& r : hwRecs) {
            int32_t u = -1, e = -1;
            if (parseBmktUserId(r.userId, u, e) && u == userId_) {
                hwForUser.insert(e);
            }
        }
        if (hwForUser != state_.enrollmentIds) {
            LOGI("Synced user=%d enrollments from sensor flash: %zu -> %zu",
                 userId_, state_.enrollmentIds.size(), hwForUser.size());
            state_.enrollmentIds = std::move(hwForUser);
            if (!state_.enrollmentIds.empty() && state_.authenticatorId == 0) {
                state_.authenticatorId = randomNonZeroInt64();
            } else if (state_.enrollmentIds.empty()) {
                state_.authenticatorId = 0;
            }
            state_.save(userId_);
        }
    }

    void setActiveCancel(std::shared_ptr<CancelToken> tok) {
        std::lock_guard<std::mutex> lk(cancelMu_);
        if (activeCancel_) activeCancel_->cancel();
        activeCancel_ = std::move(tok);
    }

    void clearActiveCancel(const std::shared_ptr<CancelToken>& tok) {
        std::lock_guard<std::mutex> lk(cancelMu_);
        if (activeCancel_ == tok) activeCancel_.reset();
    }

    void cancelCurrentOp() {
        std::lock_guard<std::mutex> lk(cancelMu_);
        if (activeCancel_) activeCancel_->cancel();
    }

    void stopWorker() {
        cancelCurrentOp();
        {
            std::lock_guard<std::mutex> lk(qMu_);
            stopping_ = true;
            qCv_.notify_all();
        }
        if (worker_.joinable()) worker_.join();
    }

    void workerLoop() {
        while (true) {
            std::function<void()> task;
            {
                std::unique_lock<std::mutex> lk(qMu_);
                qCv_.wait(lk, [this]() { return stopping_ || !queue_.empty(); });
                if (stopping_ && queue_.empty()) break;
                task = std::move(queue_.front());
                queue_.pop();
            }
            if (task) task();
        }
    }

    int32_t sensorId_;
    int32_t userId_;
    SessionCallbackClient cb_;
    UserFpState state_;
    std::set<int64_t> activeChallenges_;

    int failedAttempts_ = 0;
    int64_t lockoutUntilMs_ = 0;
    bool permanentLockout_ = false;

    std::mutex cancelMu_;
    std::shared_ptr<CancelToken> activeCancel_;

    std::mutex qMu_;
    std::condition_variable qCv_;
    std::queue<std::function<void()>> queue_;
    bool stopping_ = false;
    std::thread worker_;
};

// =============================================================================
// ISession Binder Dispatch
// =============================================================================
void* sessionOnCreate(void* args) { return args; }
void sessionOnDestroy(void* userData) { delete static_cast<FpSession*>(userData); }

bool int32ArrayAlloc(void* arrayData, int32_t length, int32_t** outBuf) {
    auto* v = static_cast<std::vector<int32_t>*>(arrayData);
    if (length < 0) {
        v->clear();
        *outBuf = nullptr;
        return true;
    }
    v->resize(static_cast<size_t>(length));
    *outBuf = length ? v->data() : nullptr;
    return true;
}

binder_status_t writeCancelResult(AParcel* out, std::shared_ptr<CancelToken> tok) {
    binder_status_t rc = writeOkStatus(out);
    if (rc != STATUS_OK) return rc;
    AIBinder* cb = makeCancelBinder(std::move(tok));
    rc = AParcel_writeStrongBinder(out, cb);
    if (cb) AIBinder_decStrong(cb);
    return rc;
}

binder_status_t sessionOnTransact(AIBinder* binder, transaction_code_t code,
                                  const AParcel* in, AParcel* out) {
    auto* sess = static_cast<FpSession*>(AIBinder_getUserData(binder));
    if (!sess) return STATUS_BAD_VALUE;

    switch (code) {
        case kTxSessGenerateChallenge:
            sess->generateChallenge();
            return writeOkStatus(out);

        case kTxSessRevokeChallenge: {
            int64_t ch = 0;
            binder_status_t rc = AParcel_readInt64(in, &ch);
            if (rc != STATUS_OK) return rc;
            sess->revokeChallenge(ch);
            return writeOkStatus(out);
        }

        case kTxSessEnroll: {
            HardwareAuthToken hat;
            binder_status_t rc = hat.readFromParcel(in);
            if (rc != STATUS_OK) return rc;
            return writeCancelResult(out, sess->enroll(hat));
        }

        case kTxSessEnrollWithContext: {
            HardwareAuthToken hat;
            binder_status_t rc = hat.readFromParcel(in);
            if (rc != STATUS_OK) return rc;
            if ((rc = skipNullableParcelable(in)) != STATUS_OK) return rc;
            return writeCancelResult(out, sess->enroll(hat));
        }

        case kTxSessAuthenticate: {
            int64_t opId = 0;
            binder_status_t rc = AParcel_readInt64(in, &opId);
            if (rc != STATUS_OK) return rc;
            return writeCancelResult(out, sess->authenticate(opId));
        }

        case kTxSessAuthenticateWithContext: {
            int64_t opId = 0;
            binder_status_t rc = AParcel_readInt64(in, &opId);
            if (rc != STATUS_OK) return rc;
            if ((rc = skipNullableParcelable(in)) != STATUS_OK) return rc;
            return writeCancelResult(out, sess->authenticate(opId));
        }

        case kTxSessDetectInteraction:
            return writeCancelResult(out, sess->detectInteraction());

        case kTxSessDetectInteractionWithContext: {
            binder_status_t rc = skipNullableParcelable(in);
            if (rc != STATUS_OK) return rc;
            return writeCancelResult(out, sess->detectInteraction());
        }

        case kTxSessEnumerateEnrollments:
            sess->enumerateEnrollments();
            return writeOkStatus(out);

        case kTxSessRemoveEnrollments: {
            std::vector<int32_t> ids;
            binder_status_t rc = AParcel_readInt32Array(in, &ids, int32ArrayAlloc);
            if (rc != STATUS_OK) return rc;
            sess->removeEnrollments(std::move(ids));
            return writeOkStatus(out);
        }

        case kTxSessGetAuthenticatorId:
            sess->getAuthenticatorId();
            return writeOkStatus(out);

        case kTxSessInvalidateAuthenticatorId:
            sess->invalidateAuthenticatorId();
            return writeOkStatus(out);

        case kTxSessResetLockout: {
            HardwareAuthToken hat;
            binder_status_t rc = hat.readFromParcel(in);
            if (rc != STATUS_OK) return rc;
            sess->resetLockout(hat);
            return writeOkStatus(out);
        }

        case kTxSessClose:
            sess->closeSession();
            return writeOkStatus(out);

        // UDFPS / display touch / context hooks: harmless no-ops for power-button sensor
        case kTxSessOnPointerDown:
        case kTxSessOnPointerUp:
        case kTxSessOnUiReady:
        case kTxSessOnPointerDownWithContext:
        case kTxSessOnPointerUpWithContext:
        case kTxSessOnContextChanged:
        case kTxSessOnPointerCancelWithContext:
        case kTxSessSetIgnoreDisplayTouches:
            return writeOkStatus(out);

        case kTxGetInterfaceVersion: {
            binder_status_t rc = writeOkStatus(out);
            return rc == STATUS_OK ? AParcel_writeInt32(out, kFingerprintAidlVersion) : rc;
        }

        case kTxGetInterfaceHash: {
            binder_status_t rc = writeOkStatus(out);
            return rc == STATUS_OK ? writeString(out, kFingerprintAidlHash) : rc;
        }

        default:
            LOGW("ISession unknown transaction %u", code);
            return STATUS_UNKNOWN_TRANSACTION;
    }
}

// =============================================================================
// IFingerprint V5 Binder Dispatch
// =============================================================================
struct FingerprintService {};

void* fpOnCreate(void* args) { return args; }
void fpOnDestroy(void* userData) { delete static_cast<FingerprintService*>(userData); }

binder_status_t writeSensorPropsElem(AParcel* p, const void* arr, size_t idx) {
    const auto* v = static_cast<const std::vector<SensorProps>*>(arr);
    binder_status_t rc = AParcel_writeInt32(p, 1);
    if (rc != STATUS_OK) return rc;
    return (*v)[idx].writeToParcel(p);
}

binder_status_t fpOnTransact(AIBinder* /*binder*/, transaction_code_t code,
                             const AParcel* in, AParcel* out) {
    if (code == kTxFpGetSensorProps) {
        g_sensor.ensureReady();

        SensorProps sp;
        sp.commonProps.sensorId = 0;
        // Class 2 (WEAK) enables Settings enrollment, Lockscreen unlock, and BiometricPrompt
        // cleanly without requiring KeyMint ISharedSecret HAT MAC signing.
        sp.commonProps.sensorStrength = SensorStrength::WEAK;
        sp.commonProps.maxEnrollmentsPerUser = 5;

        ComponentInfo ci;
        ci.componentId = "fingerprintSensor";
        ci.hardwareVersion = g_sensor.hwVersion();
        ci.firmwareVersion = g_sensor.fwVersion();
        ci.serialNumber = g_sensor.serialNumber();
        ci.softwareVersion = "x13s-synaptics-bmkt-v5";
        sp.commonProps.componentInfo.push_back(std::move(ci));

        sp.sensorType = FingerprintSensorType::POWER_BUTTON;
        SensorLocation loc;
        loc.displayId = 0;
        loc.sensorLocationX = 0;
        loc.sensorLocationY = 0;
        loc.sensorRadius = 0;
        loc.display = "";
        loc.sensorShape = 0; // CIRCLE
        sp.sensorLocations.push_back(std::move(loc));

        sp.supportsNavigationGestures = false;
        sp.supportsDetectInteraction = false;
        sp.halHandlesDisplayTouches = false;
        sp.halControlsIllumination = false;

        std::vector<SensorProps> list;
        list.push_back(std::move(sp));

        LOGI("getSensorProps(): present=%d hw=%s fw=%s sn=%s",
             g_sensor.isPresent(), list[0].commonProps.componentInfo[0].hardwareVersion.c_str(),
             list[0].commonProps.componentInfo[0].firmwareVersion.c_str(),
             list[0].commonProps.componentInfo[0].serialNumber.c_str());

        binder_status_t rc = writeOkStatus(out);
        if (rc != STATUS_OK) return rc;
        return AParcel_writeParcelableArray(out, &list, static_cast<int32_t>(list.size()),
                                            writeSensorPropsElem);
    }

    if (code == kTxFpCreateSession) {
        int32_t sensorId = 0, userId = 0;
        AIBinder* cbBinder = nullptr;
        binder_status_t rc = AParcel_readInt32(in, &sensorId);
        if (rc != STATUS_OK) return rc;
        rc = AParcel_readInt32(in, &userId);
        if (rc != STATUS_OK) return rc;
        rc = AParcel_readStrongBinder(in, &cbBinder);
        if (rc != STATUS_OK) return rc;

        auto* sess = new FpSession(sensorId, userId, cbBinder);
        if (cbBinder) AIBinder_decStrong(cbBinder);

        AIBinder* sessBinder = AIBinder_new(g_clsSession, sess);
        if (sessBinder) g_binder.markVintfStability(sessBinder);

        rc = writeOkStatus(out);
        if (rc == STATUS_OK) {
            rc = AParcel_writeStrongBinder(out, sessBinder);
        }
        if (sessBinder) AIBinder_decStrong(sessBinder);
        return rc;
    }

    if (code == kTxGetInterfaceVersion) {
        binder_status_t rc = writeOkStatus(out);
        return rc == STATUS_OK ? AParcel_writeInt32(out, kFingerprintAidlVersion) : rc;
    }

    if (code == kTxGetInterfaceHash) {
        binder_status_t rc = writeOkStatus(out);
        return rc == STATUS_OK ? writeString(out, kFingerprintAidlHash) : rc;
    }

    LOGW("IFingerprint unknown transaction %u", code);
    return STATUS_UNKNOWN_TRANSACTION;
}

} // namespace

int main() {
    signal(SIGPIPE, SIG_IGN);
    LOGI("=== ThinkPad X13s Synaptics Prometheus Fingerprint AIDL V5 HAL starting ===");

    if (!g_binder.init()) {
        LOGE("Cannot initialize libbinder_ndk runtime; exiting");
        return 1;
    }

    g_binder.setThreadPoolMax(2);

    // Probe USB sensor early (up to 5 attempts x 500ms if USB hub is still enumerating)
    for (int i = 0; i < 5; ++i) {
        if (g_sensor.ensureReady()) break;
        usleep(500000);
    }

    g_clsFingerprint = AIBinder_Class_define(kDescIFingerprint, fpOnCreate, fpOnDestroy, fpOnTransact);
    g_clsSession = AIBinder_Class_define(kDescISession, sessionOnCreate, sessionOnDestroy, sessionOnTransact);
    g_clsSessionCallback = AIBinder_Class_define(
        kDescISessionCallback,
        [](void* a) -> void* { return a; },
        [](void*) {},
        [](AIBinder*, transaction_code_t, const AParcel*, AParcel*) -> binder_status_t {
            return STATUS_UNKNOWN_TRANSACTION;
        });
    g_clsCancelSignal = AIBinder_Class_define(
        kDescICancellationSignal, cancelOnCreate, cancelOnDestroy, cancelOnTransact);

    AIBinder* serviceBinder = AIBinder_new(g_clsFingerprint, new FingerprintService());
    if (!serviceBinder) {
        LOGE("Failed creating IFingerprint AIBinder");
        return 1;
    }
    g_binder.markVintfStability(serviceBinder);

    binder_status_t status = g_binder.addService(serviceBinder, kServiceInstance);
    if (status != STATUS_OK) {
        LOGE("AServiceManager_addService(%s) failed: %d", kServiceInstance, status);
        AIBinder_decStrong(serviceBinder);
        return 1;
    }

    LOGI("Registered %s (V%d, sensor_present=%d)",
         kServiceInstance, kFingerprintAidlVersion, g_sensor.isPresent());

    g_binder.joinThreadPool();
    AIBinder_decStrong(serviceBinder);
    return 0;
}
