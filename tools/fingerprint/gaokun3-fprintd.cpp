// SPDX-License-Identifier: Apache-2.0
#include "Core.h"
#include "Transport.h"
#include "linux_store.hpp"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <systemd/sd-bus.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <iostream>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

using namespace gaokun3;
using namespace gaokun3::linux_fp;

constexpr const char* kBusName = "net.reactivated.Fprint";
constexpr const char* kManagerPath = "/net/reactivated/Fprint/Manager";
constexpr const char* kManagerIface = "net.reactivated.Fprint.Manager";
constexpr const char* kDevicePath = "/net/reactivated/Fprint/Device/0";
constexpr const char* kDeviceIface = "net.reactivated.Fprint.Device";

constexpr const char* kErrClaimDevice = "net.reactivated.Fprint.Error.ClaimDevice";
constexpr const char* kErrAlreadyInUse = "net.reactivated.Fprint.Error.AlreadyInUse";
constexpr const char* kErrInternal = "net.reactivated.Fprint.Error.Internal";
constexpr const char* kErrPermissionDenied = "net.reactivated.Fprint.Error.PermissionDenied";
constexpr const char* kErrNoEnrolledPrints = "net.reactivated.Fprint.Error.NoEnrolledPrints";
constexpr const char* kErrNoSuchDevice = "net.reactivated.Fprint.Error.NoSuchDevice";
constexpr const char* kErrInvalidFingername = "net.reactivated.Fprint.Error.InvalidFingername";
constexpr const char* kErrPrintNoMatch = "net.reactivated.Fprint.Error.NoPrintsMatch";
constexpr const char* kErrNoActionInProgress = "net.reactivated.Fprint.Error.NoActionInProgress";
constexpr const char* kErrPrintsNotDeleted = "net.reactivated.Fprint.Error.PrintsNotDeleted";
constexpr const char* kErrFingerAlreadyEnrolled = "net.reactivated.Fprint.Error.FingerAlreadyEnrolled";

std::atomic<bool> g_quit{false};

void handleSignal(int) {
    g_quit.store(true);
}

struct BusEvent {
    enum class Type {
        kEnrollStatus,
        kVerifyStatus,
        kVerifyFingerSelected,
        kVerifyFingerMatched,
        kPropsChanged,
    };
    Type type;
    std::string str;
    bool done = false;
    bool fingerPresent = false;
    bool fingerNeeded = false;
};

struct DaemonState {
    std::mutex detectMu;
    const SensorProfile* profile = nullptr;
    bool hasDeviceNode = false;
    std::string deviceName = "HUAWEI MateBook E Go Fingerprint";

    sd_bus* bus = nullptr;
    int notifyFds[2] = {-1, -1};

    std::mutex eventMu;
    std::deque<BusEvent> events;

    bool claimed = false;
    std::string claimedSender;
    UserIdentity claimedUser;

    std::atomic<bool> workerRunning{false};
    std::atomic<int> activeOp{0};  // 0=none, 1=enroll, 2=verify
    std::atomic<bool> cancelWorker{false};
    std::thread workerThread;

    std::atomic<bool> fingerPresent{false};
    std::atomic<bool> fingerNeeded{false};
    std::mutex lockMu;
    Lockout lockout{30000};

    const SensorProfile* ensureProfile() {
        std::lock_guard<std::mutex> lk(detectMu);
        if (!profile) {
            profile = Transport::detect();
            if (profile) {
                deviceName = std::string("HUAWEI MateBook E Go (") + profile->name + ")";
            }
        }
        return profile;
    }

    bool deviceAvailable() {
        return ensureProfile() != nullptr && access("/dev/gaokun3_fpcmd", R_OK | W_OK) == 0;
    }

    void pushEvent(BusEvent ev) {
        {
            std::lock_guard<std::mutex> lk(eventMu);
            events.push_back(std::move(ev));
        }
        uint8_t b = 1;
        ssize_t r = write(notifyFds[1], &b, 1);
        (void)r;
    }

    void setFingerState(bool present, bool needed) {
        bool oldP = fingerPresent.exchange(present);
        bool oldN = fingerNeeded.exchange(needed);
        if (oldP != present || oldN != needed) {
            BusEvent ev;
            ev.type = BusEvent::Type::kPropsChanged;
            ev.fingerPresent = present;
            ev.fingerNeeded = needed;
            pushEvent(std::move(ev));
        }
    }

    void stopWorker() {
        cancelWorker.store(true);
        if (workerThread.joinable()) {
            workerThread.join();
        }
        workerRunning.store(false);
        activeOp.store(0);
        cancelWorker.store(false);
        setFingerState(false, false);
    }

    void finishWorker() {
        workerRunning.store(false);
        activeOp.store(0);
    }

    void releaseClaim() {
        stopWorker();
        claimed = false;
        claimedSender.clear();
        claimedUser = UserIdentity{};
    }
};

DaemonState g_state;

int64_t monotonicMs() {
    timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

bool getSenderUid(sd_bus_message* m, uid_t* outUid) {
    sd_bus_creds* creds = nullptr;
    int r = sd_bus_query_sender_creds(m, SD_BUS_CREDS_EUID | SD_BUS_CREDS_AUGMENT, &creds);
    if (r < 0 || !creds) return false;
    uid_t uid = static_cast<uid_t>(-1);
    r = sd_bus_creds_get_euid(creds, &uid);
    sd_bus_creds_unref(creds);
    if (r < 0) return false;
    *outUid = uid;
    return true;
}

bool resolveTargetUser(sd_bus_message* m, const char* requested, UserIdentity* out) {
    if (requested && requested[0] != '\0') {
        return resolveUser(requested, out);
    }
    uid_t uid = 0;
    if (!getSenderUid(m, &uid)) return false;
    return resolveUid(uid, out);
}

bool isGreeterUsername(const std::string& name) {
    return name == "gdm" || name == "Debian-gdm" || name == "lightdm" || name == "sddm";
}

bool callerAuthorized(sd_bus_message* m, const UserIdentity& target, bool readOnlyList) {
    uid_t callerUid = static_cast<uid_t>(-1);
    if (!getSenderUid(m, &callerUid)) return false;
    if (callerUid == 0 || callerUid == target.uid) return true;
    if (readOnlyList) {
        UserIdentity caller;
        if (resolveUid(callerUid, &caller) && isGreeterUsername(caller.username)) {
            return true;
        }
    }
    return false;
}

bool checkClaimedBySender(sd_bus_message* m, sd_bus_error* retError) {
    const char* sender = sd_bus_message_get_sender(m);
    if (!g_state.claimed) {
        sd_bus_error_set(retError, kErrClaimDevice, "Device is not claimed");
        return false;
    }
    if (!sender || g_state.claimedSender != sender) {
        sd_bus_error_set(retError, kErrClaimDevice, "Device is claimed by another client");
        return false;
    }
    return true;
}

bool waitFinger(Transport& transport, bool wantPresent, int timeoutMs) {
    auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs);
    while (!g_quit.load() && !g_state.cancelWorker.load()) {
        uint8_t st = 0;
        if (transport.status(&st)) {
            bool present = (st != 0);
            g_state.setFingerState(present, true);
            if (present == wantPresent) return true;
        }
        if (timeoutMs >= 0 && std::chrono::steady_clock::now() >= deadline) {
            return false;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    return false;
}

void runEnrollWorker(UserIdentity user, std::string finger) {
    const SensorProfile* profile = g_state.ensureProfile();
    if (!profile) {
        g_state.pushEvent({BusEvent::Type::kEnrollStatus, "enroll-unknown-error", true, false, false});
        g_state.finishWorker();
        return;
    }
    Transport transport(*profile);
    if (!transport.start()) {
        std::cerr << "gaokun3-fprintd: Transport::start failed during enroll (errno="
                  << errno << ": " << strerror(errno) << ")\n";
        g_state.setFingerState(false, false);
        g_state.pushEvent({BusEvent::Type::kEnrollStatus, "enroll-unknown-error", true, false, false});
        g_state.finishWorker();
        return;
    }

    Frames taken;
    g_state.setFingerState(false, true);
    while (taken.size() < kStages && !g_quit.load() && !g_state.cancelWorker.load()) {
        if (!waitFinger(transport, true, 60000)) {
            break;
        }
        if (g_quit.load() || g_state.cancelWorker.load()) break;
        // Let the fingertip settle onto the narrow side sensor before snapshot.
        std::this_thread::sleep_for(std::chrono::milliseconds(70));
        if (g_quit.load() || g_state.cancelWorker.load()) break;

        Gaokun3Frame frame{};
        bool usable = false;
        if (!transport.capture(&frame, &usable)) {
            transport.stop();
            g_state.setFingerState(false, false);
            g_state.pushEvent({BusEvent::Type::kEnrollStatus, "enroll-failed", true, false, false});
            g_state.finishWorker();
            return;
        }

        if (!usable) {
            float cov = 0.0f, mtc = 0.0f;
            gaokun3_quality_check(&frame, &cov, &mtc);
            std::cerr << "[INFO] Enroll frame unusable: cov=" << cov << " mtc=" << mtc << "\n";
            g_state.pushEvent({BusEvent::Type::kEnrollStatus, "enroll-retry-scan", false, true, true});
        } else {
            float cov = 0.0f, mtc = 0.0f;
            gaokun3_quality_check(&frame, &cov, &mtc);
            EnrollFrame ef = checkEnrollFrame(frame, taken);
            std::cerr << "[INFO] Enroll frame: cov=" << cov << " mtc=" << mtc
                      << " status=" << static_cast<int>(ef)
                      << " stage=" << taken.size() << "/" << kStages << "\n";
            switch (ef) {
                case EnrollFrame::kTake:
                    taken.push_back(frame);
                    if (taken.size() < kStages) {
                        g_state.pushEvent(
                            {BusEvent::Type::kEnrollStatus, "enroll-stage-passed", false, true, true});
                    }
                    break;
                case EnrollFrame::kPartial:
                    g_state.pushEvent(
                        {BusEvent::Type::kEnrollStatus, "enroll-finger-not-centered", false, true, true});
                    break;
                case EnrollFrame::kRepeat:
                    g_state.pushEvent(
                        {BusEvent::Type::kEnrollStatus, "enroll-retry-scan", false, true, true});
                    break;
            }
        }

        if (taken.size() < kStages && !g_quit.load() && !g_state.cancelWorker.load()) {
            (void)waitFinger(transport, false, 15000);
        }
    }

    transport.stop();
    g_state.setFingerState(false, false);

    if (g_quit.load() || g_state.cancelWorker.load()) {
        g_state.finishWorker();
        return;
    }

    if (taken.size() < kStages) {
        g_state.pushEvent({BusEvent::Type::kEnrollStatus, "enroll-failed", true, false, false});
        g_state.finishWorker();
        return;
    }

    UserDatabase db(user, *profile);
    if (!db.load() || !db.upsertFinger(finger, std::move(taken))) {
        g_state.pushEvent({BusEvent::Type::kEnrollStatus, "enroll-failed", true, false, false});
        g_state.finishWorker();
        return;
    }

    g_state.pushEvent({BusEvent::Type::kEnrollStatus, "enroll-completed", true, false, false});
    g_state.finishWorker();
}

void runVerifyWorker(UserIdentity user, std::string requestedFinger) {
    const SensorProfile* profile = g_state.ensureProfile();
    if (!profile) {
        g_state.pushEvent({BusEvent::Type::kVerifyStatus, "verify-unknown-error", true, false, false});
        g_state.finishWorker();
        return;
    }
    UserDatabase db(user, *profile);
    if (!db.load() || db.store().enrollments.empty()) {
        g_state.pushEvent({BusEvent::Type::kVerifyStatus, "verify-unknown-error", true, false, false});
        g_state.finishWorker();
        return;
    }

    int32_t filterId = -1;
    if (!requestedFinger.empty() && requestedFinger != "any") {
        filterId = db.idForFinger(requestedFinger);
        if (filterId < 0) {
            g_state.pushEvent({BusEvent::Type::kVerifyStatus, "verify-unknown-error", true, false, false});
            g_state.finishWorker();
            return;
        }
    }

    {
        std::lock_guard<std::mutex> lk(g_state.lockMu);
        int64_t rem = g_state.lockout.remaining(db.store().failures, monotonicMs());
        if (rem > 0) {
            g_state.pushEvent({BusEvent::Type::kVerifyStatus, "verify-unknown-error", true, false, false});
            g_state.finishWorker();
            return;
        }
    }

    prepare(db.store().enrollments);

    Transport transport(*profile);
    if (!transport.start()) {
        std::cerr << "gaokun3-fprintd: Transport::start failed during verify (errno="
                  << errno << ": " << strerror(errno) << ")\n";
        g_state.pushEvent({BusEvent::Type::kVerifyStatus, "verify-unknown-error", true, false, false});
        g_state.finishWorker();
        return;
    }

    g_state.setFingerState(false, true);
    while (!g_quit.load() && !g_state.cancelWorker.load()) {
        if (!waitFinger(transport, true, 60000)) {
            if (!g_quit.load() && !g_state.cancelWorker.load()) {
                g_state.pushEvent({BusEvent::Type::kVerifyStatus, "verify-no-match", true, false, false});
            }
            break;
        }
        if (g_quit.load() || g_state.cancelWorker.load()) break;
        // Let the fingertip settle onto the narrow side sensor before snapshot.
        std::this_thread::sleep_for(std::chrono::milliseconds(70));
        if (g_quit.load() || g_state.cancelWorker.load()) break;

        Gaokun3Frame frame{};
        bool usable = false;
        if (!transport.capture(&frame, &usable)) {
            g_state.pushEvent({BusEvent::Type::kVerifyStatus, "verify-unknown-error", true, false, false});
            break;
        }
        if (!usable) {
            float cov = 0.0f, mtc = 0.0f;
            gaokun3_quality_check(&frame, &cov, &mtc);
            std::cerr << "[INFO] Verify frame unusable: cov=" << cov << " mtc=" << mtc << "\n";
            g_state.pushEvent({BusEvent::Type::kVerifyStatus, "verify-retry-scan", false, true, true});
            (void)waitFinger(transport, false, 15000);
            continue;
        }

        FrameFeatures probe(frame);
        float bestScore = -1.0f;
        float bestSingle = 0.0f;
        size_t bestIdx = 0;
        for (size_t i = 0; i < db.store().enrollments.size(); ++i) {
            const auto& e = db.store().enrollments[i];
            if (filterId > 0 && e.id != filterId) continue;
            float single = 0.0f;
            float s = score(probe, e, &single, 4);
            if (s > bestScore) {
                bestScore = s;
                bestSingle = single;
                bestIdx = i;
            }
        }

        std::cerr << "[INFO] Verify score: best=" << bestScore
                  << " single=" << bestSingle
                  << " threshold=" << kMatchThreshold << "\n";

        if (bestScore >= kMatchThreshold) {
            auto& matched = db.store().enrollments[bestIdx];
            if (shouldLearn(probe, matched, bestScore, bestSingle, 4)) {
                learn(matched, frame);
            }
            db.store().failures = 0;
            {
                std::lock_guard<std::mutex> lk(g_state.lockMu);
                g_state.lockout.reset();
            }
            (void)db.save();
            g_state.pushEvent({BusEvent::Type::kVerifyFingerMatched, db.nameForId(matched.id), false, false, false});
            g_state.pushEvent({BusEvent::Type::kVerifyStatus, "verify-match", true, true, false});
            break;
        }

        db.store().failures++;
        (void)db.save();
        g_state.pushEvent({BusEvent::Type::kVerifyStatus, "verify-no-match", true, true, false});
        break;
    }

    transport.stop();
    g_state.setFingerState(false, false);
    g_state.finishWorker();
}

int methodGetDevices(sd_bus_message* m, void*, sd_bus_error*) {
    sd_bus_message* reply = nullptr;
    int r = sd_bus_message_new_method_return(m, &reply);
    if (r < 0) return r;
    r = sd_bus_message_open_container(reply, 'a', "o");
    if (r < 0) {
        sd_bus_message_unref(reply);
        return r;
    }
    if (g_state.deviceAvailable()) {
        r = sd_bus_message_append(reply, "o", kDevicePath);
        if (r < 0) {
            sd_bus_message_unref(reply);
            return r;
        }
    }
    r = sd_bus_message_close_container(reply);
    if (r < 0) {
        sd_bus_message_unref(reply);
        return r;
    }
    r = sd_bus_send(nullptr, reply, nullptr);
    sd_bus_message_unref(reply);
    return r;
}

int methodGetDefaultDevice(sd_bus_message* m, void*, sd_bus_error* retError) {
    if (!g_state.deviceAvailable()) {
        return sd_bus_error_set(retError, kErrNoSuchDevice, "No gaokun3 fingerprint sensor detected");
    }
    return sd_bus_reply_method_return(m, "o", kDevicePath);
}

int methodListEnrolledFingers(sd_bus_message* m, void*, sd_bus_error* retError) {
    const char* username = nullptr;
    int r = sd_bus_message_read(m, "s", &username);
    if (r < 0) return r;

    UserIdentity target;
    if (!resolveTargetUser(m, username, &target)) {
        return sd_bus_error_set(retError, SD_BUS_ERROR_INVALID_ARGS, "Unknown user");
    }
    if (!callerAuthorized(m, target, true)) {
        return sd_bus_error_set(retError, kErrPermissionDenied, "Not authorized to list prints");
    }
    const SensorProfile* profile = g_state.ensureProfile();
    if (!profile) {
        return sd_bus_error_set(retError, kErrNoSuchDevice, "No fingerprint sensor");
    }

    UserDatabase db(target, *profile);
    if (!db.load()) {
        return sd_bus_error_set(retError, kErrInternal, "Fingerprint database corrupted or unreadable");
    }
    auto names = db.enrolledFingerNames();
    if (names.empty()) {
        return sd_bus_error_set(retError, kErrNoEnrolledPrints, "Failed to discover prints");
    }

    sd_bus_message* reply = nullptr;
    r = sd_bus_message_new_method_return(m, &reply);
    if (r < 0) return r;
    r = sd_bus_message_open_container(reply, 'a', "s");
    if (r < 0) {
        sd_bus_message_unref(reply);
        return r;
    }
    for (const auto& name : names) {
        r = sd_bus_message_append(reply, "s", name.c_str());
        if (r < 0) {
            sd_bus_message_unref(reply);
            return r;
        }
    }
    r = sd_bus_message_close_container(reply);
    if (r < 0) {
        sd_bus_message_unref(reply);
        return r;
    }
    r = sd_bus_send(nullptr, reply, nullptr);
    sd_bus_message_unref(reply);
    return r;
}

int methodDeleteEnrolledFingers(sd_bus_message* m, void*, sd_bus_error* retError) {
    const char* username = nullptr;
    int r = sd_bus_message_read(m, "s", &username);
    if (r < 0) return r;

    UserIdentity target;
    if (!resolveTargetUser(m, username, &target)) {
        return sd_bus_error_set(retError, SD_BUS_ERROR_INVALID_ARGS, "Unknown user");
    }
    if (!callerAuthorized(m, target, false)) {
        return sd_bus_error_set(retError, kErrPermissionDenied, "Not authorized to delete prints");
    }
    const SensorProfile* profile = g_state.ensureProfile();
    if (!profile) {
        return sd_bus_error_set(retError, kErrNoSuchDevice, "No fingerprint sensor");
    }
    if (g_state.workerRunning.load()) {
        return sd_bus_error_set(retError, kErrAlreadyInUse, "Device operation in progress");
    }

    UserDatabase db(target, *profile);
    if (!db.load()) {
        return sd_bus_error_set(retError, kErrInternal, "Fingerprint database corrupted or unreadable");
    }
    if (!db.clearAll()) {
        return sd_bus_error_set(retError, kErrPrintsNotDeleted, "Failed to delete enrolled prints");
    }
    return sd_bus_reply_method_return(m, "");
}

int methodDeleteEnrolledFingers2(sd_bus_message* m, void*, sd_bus_error* retError) {
    if (!checkClaimedBySender(m, retError)) return -EACCES;
    const SensorProfile* profile = g_state.ensureProfile();
    if (!profile) {
        return sd_bus_error_set(retError, kErrNoSuchDevice, "No fingerprint sensor");
    }
    if (g_state.workerRunning.load()) {
        return sd_bus_error_set(retError, kErrAlreadyInUse, "Device operation in progress");
    }
    UserDatabase db(g_state.claimedUser, *profile);
    if (!db.load()) {
        return sd_bus_error_set(retError, kErrInternal, "Fingerprint database corrupted or unreadable");
    }
    if (!db.clearAll()) {
        return sd_bus_error_set(retError, kErrPrintsNotDeleted, "Failed to delete enrolled prints");
    }
    return sd_bus_reply_method_return(m, "");
}

int methodDeleteEnrolledFinger(sd_bus_message* m, void*, sd_bus_error* retError) {
    if (!checkClaimedBySender(m, retError)) return -EACCES;
    const SensorProfile* profile = g_state.ensureProfile();
    if (!profile) {
        return sd_bus_error_set(retError, kErrNoSuchDevice, "No fingerprint sensor");
    }
    const char* finger = nullptr;
    int r = sd_bus_message_read(m, "s", &finger);
    if (r < 0) return r;
    if (!finger || !isValidFingerName(finger)) {
        return sd_bus_error_set(retError, kErrInvalidFingername, "Invalid finger name");
    }
    if (g_state.workerRunning.load()) {
        return sd_bus_error_set(retError, kErrAlreadyInUse, "Device operation in progress");
    }
    UserDatabase db(g_state.claimedUser, *profile);
    if (!db.load()) {
        return sd_bus_error_set(retError, kErrInternal, "Fingerprint database corrupted or unreadable");
    }
    if (db.idForFinger(finger) < 0) {
        return sd_bus_error_set(retError, kErrNoEnrolledPrints, "Finger not enrolled");
    }
    if (!db.removeFinger(finger)) {
        return sd_bus_error_set(retError, kErrPrintsNotDeleted, "Failed to delete enrolled finger");
    }
    return sd_bus_reply_method_return(m, "");
}

int methodClaim(sd_bus_message* m, void*, sd_bus_error* retError) {
    if (!g_state.deviceAvailable()) {
        return sd_bus_error_set(retError, kErrNoSuchDevice, "No fingerprint sensor detected");
    }
    const char* username = nullptr;
    int r = sd_bus_message_read(m, "s", &username);
    if (r < 0) return r;

    UserIdentity target;
    if (!resolveTargetUser(m, username, &target)) {
        return sd_bus_error_set(retError, SD_BUS_ERROR_INVALID_ARGS, "Unknown user");
    }
    if (!callerAuthorized(m, target, false)) {
        return sd_bus_error_set(retError, kErrPermissionDenied, "Not authorized to claim device");
    }
    const char* sender = sd_bus_message_get_sender(m);
    if (!sender) {
        return sd_bus_error_set(retError, kErrInternal, "Missing D-Bus sender");
    }
    if (g_state.claimed) {
        return sd_bus_error_set(retError, kErrAlreadyInUse, "Device already claimed");
    }

    g_state.claimed = true;
    g_state.claimedSender = sender;
    g_state.claimedUser = std::move(target);
    return sd_bus_reply_method_return(m, "");
}

int methodRelease(sd_bus_message* m, void*, sd_bus_error* retError) {
    if (!checkClaimedBySender(m, retError)) return -EACCES;
    g_state.releaseClaim();
    return sd_bus_reply_method_return(m, "");
}

int methodEnrollStart(sd_bus_message* m, void*, sd_bus_error* retError) {
    if (!checkClaimedBySender(m, retError)) return -EACCES;
    const char* finger = nullptr;
    int r = sd_bus_message_read(m, "s", &finger);
    if (r < 0) return r;
    if (!finger || !isValidFingerName(finger)) {
        return sd_bus_error_set(retError, kErrInvalidFingername, "Invalid finger name");
    }
    if (g_state.workerRunning.load()) {
        return sd_bus_error_set(retError, kErrAlreadyInUse, "Operation already in progress");
    }

    const SensorProfile* profile = g_state.ensureProfile();
    if (!profile) {
        return sd_bus_error_set(retError, kErrNoSuchDevice, "No fingerprint sensor");
    }

    UserDatabase db(g_state.claimedUser, *profile);
    if (!db.load()) {
        return sd_bus_error_set(retError, kErrInternal, "Fingerprint database corrupted or unreadable");
    }
    if (db.idForFinger(finger) > 0) {
        return sd_bus_error_set(retError, kErrFingerAlreadyEnrolled, "Finger is already enrolled");
    }
    if (db.allocateId(finger) < 0) {
        return sd_bus_error_set(retError, kErrInternal, "Maximum enrolled fingers reached (5)");
    }

    if (g_state.workerThread.joinable()) g_state.workerThread.join();
    g_state.cancelWorker.store(false);
    g_state.activeOp.store(1);
    g_state.workerRunning.store(true);
    std::string fingerStr(finger);
    UserIdentity user = g_state.claimedUser;
    g_state.workerThread = std::thread([user, fingerStr]() { runEnrollWorker(user, fingerStr); });
    return sd_bus_reply_method_return(m, "");
}

int methodEnrollStop(sd_bus_message* m, void*, sd_bus_error* retError) {
    if (!checkClaimedBySender(m, retError)) return -EACCES;
    if (!g_state.workerRunning.load() || g_state.activeOp.load() != 1) {
        return sd_bus_error_set(retError, kErrNoActionInProgress, "No enrollment in progress");
    }
    g_state.stopWorker();
    return sd_bus_reply_method_return(m, "");
}

int methodVerifyStart(sd_bus_message* m, void*, sd_bus_error* retError) {
    if (!checkClaimedBySender(m, retError)) return -EACCES;
    const SensorProfile* profile = g_state.ensureProfile();
    if (!profile) {
        return sd_bus_error_set(retError, kErrNoSuchDevice, "No fingerprint sensor");
    }
    const char* finger = nullptr;
    int r = sd_bus_message_read(m, "s", &finger);
    if (r < 0) return r;
    std::string fingerStr = finger ? finger : "";
    if (!fingerStr.empty() && fingerStr != "any" && !isValidFingerName(fingerStr)) {
        return sd_bus_error_set(retError, kErrInvalidFingername, "Invalid finger name");
    }
    if (g_state.workerRunning.load()) {
        return sd_bus_error_set(retError, kErrAlreadyInUse, "Operation already in progress");
    }

    UserDatabase db(g_state.claimedUser, *profile);
    if (!db.load()) {
        return sd_bus_error_set(retError, kErrInternal, "Fingerprint database corrupted or unreadable");
    }
    if (db.store().enrollments.empty()) {
        return sd_bus_error_set(retError, kErrNoEnrolledPrints, "No enrolled prints");
    }
    if (!fingerStr.empty() && fingerStr != "any" && db.idForFinger(fingerStr) < 0) {
        return sd_bus_error_set(retError, kErrPrintNoMatch, "Requested finger is not enrolled");
    }

    std::string selected = fingerStr.empty() ? "any" : fingerStr;
    sd_bus_emit_signal(g_state.bus, kDevicePath, kDeviceIface, "VerifyFingerSelected", "s",
                       selected.c_str());

    if (g_state.workerThread.joinable()) g_state.workerThread.join();
    g_state.cancelWorker.store(false);
    g_state.activeOp.store(2);
    g_state.workerRunning.store(true);
    UserIdentity user = g_state.claimedUser;
    g_state.workerThread = std::thread([user, selected]() { runVerifyWorker(user, selected); });
    return sd_bus_reply_method_return(m, "");
}

int methodVerifyStop(sd_bus_message* m, void*, sd_bus_error* retError) {
    if (!checkClaimedBySender(m, retError)) return -EACCES;
    if (!g_state.workerRunning.load() || g_state.activeOp.load() != 2) {
        return sd_bus_error_set(retError, kErrNoActionInProgress, "No verification in progress");
    }
    g_state.stopWorker();
    return sd_bus_reply_method_return(m, "");
}

int appendDevicePropertyVariant(sd_bus_message* msg, const char* prop) {
    if (strcmp(prop, "name") == 0) {
        (void)g_state.ensureProfile();
        std::lock_guard<std::mutex> lk(g_state.detectMu);
        return sd_bus_message_append(msg, "v", "s", g_state.deviceName.c_str());
    }
    if (strcmp(prop, "num-enroll-stages") == 0) {
        return sd_bus_message_append(msg, "v", "i", static_cast<int32_t>(kStages));
    }
    if (strcmp(prop, "scan-type") == 0) {
        return sd_bus_message_append(msg, "v", "s", "press");
    }
    if (strcmp(prop, "finger-present") == 0) {
        return sd_bus_message_append(msg, "v", "b", g_state.fingerPresent.load() ? 1 : 0);
    }
    if (strcmp(prop, "finger-needed") == 0) {
        return sd_bus_message_append(msg, "v", "b", g_state.fingerNeeded.load() ? 1 : 0);
    }
    return -ENOENT;
}

int appendDeviceAllProperties(sd_bus_message* msg) {
    static constexpr const char* kProps[] = {
        "name", "num-enroll-stages", "scan-type", "finger-present", "finger-needed",
    };
    int r = sd_bus_message_open_container(msg, 'a', "{sv}");
    if (r < 0) return r;
    for (const char* prop : kProps) {
        r = sd_bus_message_open_container(msg, 'e', "sv");
        if (r < 0) return r;
        r = sd_bus_message_append(msg, "s", prop);
        if (r < 0) return r;
        r = appendDevicePropertyVariant(msg, prop);
        if (r < 0) return r;
        r = sd_bus_message_close_container(msg);
        if (r < 0) return r;
    }
    return sd_bus_message_close_container(msg);
}

void emitFingerPropsChanged() {
    sd_bus_message* sig = nullptr;
    if (sd_bus_message_new_signal(g_state.bus, &sig, kDevicePath,
                                  "org.freedesktop.DBus.Properties", "PropertiesChanged") < 0) {
        return;
    }
    int fp = g_state.fingerPresent.load() ? 1 : 0;
    int fn = g_state.fingerNeeded.load() ? 1 : 0;
    if (sd_bus_message_append(sig, "s", kDeviceIface) >= 0 &&
        sd_bus_message_open_container(sig, 'a', "{sv}") >= 0 &&
        sd_bus_message_append(sig, "{sv}", "finger-present", "b", fp) >= 0 &&
        sd_bus_message_append(sig, "{sv}", "finger-needed", "b", fn) >= 0 &&
        sd_bus_message_close_container(sig) >= 0 &&
        sd_bus_message_open_container(sig, 'a', "s") >= 0 &&
        sd_bus_message_close_container(sig) >= 0) {
        sd_bus_send(g_state.bus, sig, nullptr);
    }
    sd_bus_message_unref(sig);
}

int onNameOwnerChanged(sd_bus_message* m, void*, sd_bus_error*) {
    const char* name = nullptr;
    const char* oldOwner = nullptr;
    const char* newOwner = nullptr;
    if (sd_bus_message_read(m, "sss", &name, &oldOwner, &newOwner) < 0) return 0;
    if (g_state.claimed && oldOwner && (!newOwner || newOwner[0] == '\0') &&
        g_state.claimedSender == oldOwner) {
        g_state.releaseClaim();
    }
    return 0;
}

void flushEvents() {
    uint8_t sink[64];
    while (read(g_state.notifyFds[0], sink, sizeof(sink)) > 0) {
    }
    std::deque<BusEvent> batch;
    {
        std::lock_guard<std::mutex> lk(g_state.eventMu);
        batch.swap(g_state.events);
    }
    for (const auto& ev : batch) {
        switch (ev.type) {
            case BusEvent::Type::kEnrollStatus:
                sd_bus_emit_signal(g_state.bus, kDevicePath, kDeviceIface, "EnrollStatus", "sb",
                                   ev.str.c_str(), ev.done ? 1 : 0);
                break;
            case BusEvent::Type::kVerifyStatus:
                sd_bus_emit_signal(g_state.bus, kDevicePath, kDeviceIface, "VerifyStatus", "sb",
                                   ev.str.c_str(), ev.done ? 1 : 0);
                break;
            case BusEvent::Type::kVerifyFingerSelected:
                sd_bus_emit_signal(g_state.bus, kDevicePath, kDeviceIface, "VerifyFingerSelected", "s",
                                   ev.str.c_str());
                break;
            case BusEvent::Type::kVerifyFingerMatched:
                sd_bus_emit_signal(g_state.bus, kDevicePath, kDeviceIface, "VerifyFingerMatched", "s",
                                   ev.str.c_str());
                break;
            case BusEvent::Type::kPropsChanged:
                emitFingerPropsChanged();
                break;
        }
    }
}

const sd_bus_vtable kManagerVtable[] = {
    SD_BUS_VTABLE_START(0),
    SD_BUS_METHOD("GetDevices", "", "ao", methodGetDevices, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_METHOD("GetDefaultDevice", "", "o", methodGetDefaultDevice, SD_BUS_VTABLE_UNPRIVILEGED),
    SD_BUS_VTABLE_END,
};

constexpr const char* kDeviceIntrospectionXml = R"XML(<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <interface name="org.freedesktop.DBus.Peer">
    <method name="Ping"/>
    <method name="GetMachineId">
      <arg type="s" name="machine_uuid" direction="out"/>
    </method>
  </interface>
  <interface name="org.freedesktop.DBus.Introspectable">
    <method name="Introspect">
      <arg type="s" name="xml_data" direction="out"/>
    </method>
  </interface>
  <interface name="org.freedesktop.DBus.Properties">
    <method name="Get">
      <arg type="s" name="interface_name" direction="in"/>
      <arg type="s" name="property_name" direction="in"/>
      <arg type="v" name="value" direction="out"/>
    </method>
    <method name="GetAll">
      <arg type="s" name="interface_name" direction="in"/>
      <arg type="a{sv}" name="properties" direction="out"/>
    </method>
    <method name="Set">
      <arg type="s" name="interface_name" direction="in"/>
      <arg type="s" name="property_name" direction="in"/>
      <arg type="v" name="value" direction="in"/>
    </method>
    <signal name="PropertiesChanged">
      <arg type="s" name="interface_name"/>
      <arg type="a{sv}" name="changed_properties"/>
      <arg type="as" name="invalidated_properties"/>
    </signal>
  </interface>
  <interface name="net.reactivated.Fprint.Device">
    <method name="ListEnrolledFingers">
      <arg type="s" name="username" direction="in"/>
      <arg type="as" name="enrolled_fingers" direction="out"/>
    </method>
    <method name="DeleteEnrolledFingers">
      <arg type="s" name="username" direction="in"/>
    </method>
    <method name="DeleteEnrolledFingers2"/>
    <method name="DeleteEnrolledFinger">
      <arg type="s" name="finger_name" direction="in"/>
    </method>
    <method name="Claim">
      <arg type="s" name="username" direction="in"/>
    </method>
    <method name="Release"/>
    <method name="VerifyStart">
      <arg type="s" name="finger_name" direction="in"/>
    </method>
    <method name="VerifyStop"/>
    <method name="EnrollStart">
      <arg type="s" name="finger_name" direction="in"/>
    </method>
    <method name="EnrollStop"/>
    <signal name="VerifyFingerSelected">
      <arg type="s" name="finger_name"/>
    </signal>
    <signal name="VerifyFingerMatched">
      <arg type="s" name="finger_name"/>
    </signal>
    <signal name="VerifyStatus">
      <arg type="s" name="result"/>
      <arg type="b" name="done"/>
    </signal>
    <signal name="EnrollStatus">
      <arg type="s" name="result"/>
      <arg type="b" name="done"/>
    </signal>
    <property name="name" type="s" access="read"/>
    <property name="num-enroll-stages" type="i" access="read"/>
    <property name="scan-type" type="s" access="read"/>
    <property name="finger-present" type="b" access="read"/>
    <property name="finger-needed" type="b" access="read"/>
  </interface>
</node>
)XML";

int handleDeviceMethodResult(int r) {
    return (r >= 0) ? 1 : r;
}

int deviceObjectHandler(sd_bus_message* m, void* userdata, sd_bus_error* retError) {
    if (sd_bus_message_is_method_call(m, "org.freedesktop.DBus.Introspectable", "Introspect")) {
        return handleDeviceMethodResult(sd_bus_reply_method_return(m, "s", kDeviceIntrospectionXml));
    }

    if (sd_bus_message_is_method_call(m, "org.freedesktop.DBus.Properties", "Get")) {
        const char* iface = nullptr;
        const char* prop = nullptr;
        int r = sd_bus_message_read(m, "ss", &iface, &prop);
        if (r < 0) return r;
        if (!iface || strcmp(iface, kDeviceIface) != 0) {
            return sd_bus_error_set(retError, SD_BUS_ERROR_UNKNOWN_INTERFACE, "Unknown interface");
        }
        sd_bus_message* reply = nullptr;
        r = sd_bus_message_new_method_return(m, &reply);
        if (r < 0) return r;
        int ar = prop ? appendDevicePropertyVariant(reply, prop) : -ENOENT;
        if (ar == -ENOENT) {
            sd_bus_message_unref(reply);
            return sd_bus_error_set(retError, SD_BUS_ERROR_UNKNOWN_PROPERTY, "Unknown property");
        }
        if (ar < 0) {
            sd_bus_message_unref(reply);
            return ar;
        }
        r = sd_bus_send(nullptr, reply, nullptr);
        sd_bus_message_unref(reply);
        return handleDeviceMethodResult(r);
    }

    if (sd_bus_message_is_method_call(m, "org.freedesktop.DBus.Properties", "GetAll")) {
        const char* iface = nullptr;
        int r = sd_bus_message_read(m, "s", &iface);
        if (r < 0) return r;
        sd_bus_message* reply = nullptr;
        r = sd_bus_message_new_method_return(m, &reply);
        if (r < 0) return r;
        if (!iface || iface[0] == '\0' || strcmp(iface, kDeviceIface) == 0) {
            r = appendDeviceAllProperties(reply);
        } else {
            r = sd_bus_message_open_container(reply, 'a', "{sv}");
            if (r >= 0) r = sd_bus_message_close_container(reply);
        }
        if (r < 0) {
            sd_bus_message_unref(reply);
            return r;
        }
        r = sd_bus_send(nullptr, reply, nullptr);
        sd_bus_message_unref(reply);
        return handleDeviceMethodResult(r);
    }

    if (sd_bus_message_is_method_call(m, "org.freedesktop.DBus.Properties", "Set")) {
        return sd_bus_error_set(retError, SD_BUS_ERROR_PROPERTY_READ_ONLY, "Property is read-only");
    }

    struct DispatchEntry {
        const char* member;
        int (*fn)(sd_bus_message*, void*, sd_bus_error*);
    };
    static const DispatchEntry kMethods[] = {
        {"ListEnrolledFingers", methodListEnrolledFingers},
        {"DeleteEnrolledFingers", methodDeleteEnrolledFingers},
        {"DeleteEnrolledFingers2", methodDeleteEnrolledFingers2},
        {"DeleteEnrolledFinger", methodDeleteEnrolledFinger},
        {"Claim", methodClaim},
        {"Release", methodRelease},
        {"VerifyStart", methodVerifyStart},
        {"VerifyStop", methodVerifyStop},
        {"EnrollStart", methodEnrollStart},
        {"EnrollStop", methodEnrollStop},
    };
    for (const auto& entry : kMethods) {
        if (sd_bus_message_is_method_call(m, kDeviceIface, entry.member)) {
            return handleDeviceMethodResult(entry.fn(m, userdata, retError));
        }
    }
    return 0;
}

}  // namespace

int main(int argc, char** argv) {
    (void)argc;
    (void)argv;

    struct sigaction sa {};
    sa.sa_handler = handleSignal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, nullptr);
    sigaction(SIGTERM, &sa, nullptr);

    if (pipe2(g_state.notifyFds, O_NONBLOCK | O_CLOEXEC) != 0) {
        perror("pipe2");
        return 1;
    }

    (void)g_state.ensureProfile();

    int r = sd_bus_open_system(&g_state.bus);
    if (r < 0) {
        std::cerr << "gaokun3-fprintd: failed to connect to system bus: " << strerror(-r) << "\n";
        return 1;
    }

    r = sd_bus_add_object_vtable(g_state.bus, nullptr, kManagerPath, kManagerIface, kManagerVtable, nullptr);
    if (r < 0) {
        std::cerr << "gaokun3-fprintd: failed to add Manager vtable: " << strerror(-r) << "\n";
        return 1;
    }

    r = sd_bus_add_object(g_state.bus, nullptr, kDevicePath, deviceObjectHandler, nullptr);
    if (r < 0) {
        std::cerr << "gaokun3-fprintd: failed to add Device object: " << strerror(-r) << "\n";
        return 1;
    }

    r = sd_bus_match_signal(g_state.bus, nullptr, "org.freedesktop.DBus", "/org/freedesktop/DBus",
                            "org.freedesktop.DBus", "NameOwnerChanged", onNameOwnerChanged, nullptr);
    if (r < 0) {
        std::cerr << "gaokun3-fprintd: warning: failed to subscribe NameOwnerChanged: "
                  << strerror(-r) << "\n";
    }

    r = sd_bus_request_name(g_state.bus, kBusName, 0);
    if (r < 0) {
        std::cerr << "gaokun3-fprintd: failed to acquire D-Bus name " << kBusName << ": "
                  << strerror(-r) << "\n";
        return 1;
    }

    while (!g_quit.load()) {
        flushEvents();
        do {
            r = sd_bus_process(g_state.bus, nullptr);
            flushEvents();
        } while (r > 0 && !g_quit.load());
        if (r < 0) break;

        int busFd = sd_bus_get_fd(g_state.bus);
        int busEvents = sd_bus_get_events(g_state.bus);
        uint64_t usec = 0;
        r = sd_bus_get_timeout(g_state.bus, &usec);
        int timeoutMs = -1;
        if (r >= 0 && usec != UINT64_MAX) {
            uint64_t now = 0;
            timespec ts{};
            clock_gettime(CLOCK_MONOTONIC, &ts);
            now = static_cast<uint64_t>(ts.tv_sec) * 1000000ULL + ts.tv_nsec / 1000ULL;
            timeoutMs = (usec > now) ? static_cast<int>((usec - now) / 1000ULL + 1ULL) : 0;
            if (timeoutMs > 1000) timeoutMs = 1000;
        } else {
            timeoutMs = 1000;
        }

        struct pollfd fds[2]{};
        fds[0].fd = busFd;
        fds[0].events = static_cast<short>(busEvents);
        fds[1].fd = g_state.notifyFds[0];
        fds[1].events = POLLIN;
        int pr = poll(fds, 2, timeoutMs);
        if (pr < 0 && errno != EINTR) break;
    }

    g_state.releaseClaim();
    sd_bus_unref(g_state.bus);
    close(g_state.notifyFds[0]);
    close(g_state.notifyFds[1]);
    return 0;
}
