// SPDX-License-Identifier: Apache-2.0
#include "Core.h"
#include "Transport.h"
#include "linux_store.hpp"

#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <sys/stat.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <string>
#include <thread>
#include <vector>

namespace {

using namespace gaokun3;
using namespace gaokun3::linux_fp;

std::atomic<bool> g_stop{false};

void handleSignal(int) {
    g_stop.store(true);
}

bool fileExists(const char* path) {
    struct stat st {};
    return stat(path, &st) == 0 && S_ISREG(st.st_mode);
}

void printFirmwareHelp(const SensorProfile* profile) {
    std::cerr << "Hint: verify firmware files under /lib/firmware/qcom/sc8280xp/HUAWEI/gaokun3/:\n"
              << "  - fingerpr.mbn (TrustZone fingerprint TA from Windows driver QcTreeExtOem8280.cab)\n";
    if (!profile || profile->sensor == Sensor::kGoodix) {
        std::cerr << "  - gaokun3-goodix-cfg.bin (Goodix GDIX5125 224-byte template from gfspi.dll)\n";
    }
}

void printStartFailure(const SensorProfile* profile) {
    int err = errno;
    std::cerr << "Error: failed to start fingerprint session (errno=" << err
              << ": " << strerror(err) << ").\n";
    if (err == EACCES || err == EPERM) {
        std::cerr << "Hint: run with sudo / root privileges to access /dev/gaokun3_fpcmd.\n";
    } else if (err == ENOENT) {
        printFirmwareHelp(profile);
    }
}

bool waitForFingerState(Transport& transport, bool wantPresent, int timeoutMs) {
    auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs);
    while (!g_stop.load()) {
        uint8_t st = 0;
        if (transport.status(&st)) {
            if ((st != 0) == wantPresent) return true;
        }
        if (timeoutMs >= 0 && std::chrono::steady_clock::now() >= deadline) {
            return false;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    return false;
}

int cmdDetect() {
    const SensorProfile* profile = Transport::detect();
    if (!profile) {
        std::cout << "Sensor: not detected (GPIO61/62 straps returned none/unknown or /dev/gpiochip* unreadable)\n";
        return 1;
    }
    std::cout << "Sensor: " << profile->name
              << " (" << profile->width << "x" << profile->height << ")\n";
    std::cout << "Device /dev/gaokun3_fpcmd: "
              << (access("/dev/gaokun3_fpcmd", F_OK) == 0 ? "present" : "MISSING") << "\n";
    std::cout << "Firmware fingerpr.mbn: "
              << (fileExists("/lib/firmware/qcom/sc8280xp/HUAWEI/gaokun3/fingerpr.mbn") ? "present" : "MISSING")
              << "\n";
    if (profile->sensor == Sensor::kGoodix) {
        std::cout << "Firmware gaokun3-goodix-cfg.bin: "
                  << (fileExists("/lib/firmware/qcom/sc8280xp/HUAWEI/gaokun3/gaokun3-goodix-cfg.bin")
                          ? "present"
                          : "MISSING")
                  << "\n";
    }
    return 0;
}

int cmdStatus(const std::string& username) {
    if (cmdDetect() != 0) return 1;
    const SensorProfile* profile = Transport::detect();
    UserIdentity user;
    if (!resolveUser(username, &user)) {
        std::cerr << "Error: unknown user '" << username << "'\n";
        return 1;
    }
    UserDatabase db(user, *profile);
    db.load();
    auto names = db.enrolledFingerNames();
    std::cout << "User: " << user.username << " (uid=" << user.uid << ")\n";
    std::cout << "Enrolled fingers (" << names.size() << "/" << kMaxFingers << "):";
    if (names.empty()) {
        std::cout << " none\n";
    } else {
        std::cout << "\n";
        for (size_t i = 0; i < db.store().enrollments.size(); ++i) {
            std::cout << "  - " << db.nameForId(db.store().enrollments[i].id)
                      << " (" << db.store().enrollments[i].frames.size() << " frames)\n";
        }
    }
    return 0;
}

int cmdEnroll(const std::string& finger, const std::string& username) {
    if (!isValidFingerName(finger)) {
        std::cerr << "Error: invalid finger name '" << finger << "'. Valid names:\n";
        for (const char* f : kStandardFingers) std::cerr << "  " << f << "\n";
        return 1;
    }
    const SensorProfile* profile = Transport::detect();
    if (!profile) {
        std::cerr << "Error: fingerprint sensor not detected\n";
        return 1;
    }
    UserIdentity user;
    if (!resolveUser(username, &user)) {
        std::cerr << "Error: unknown user '" << username << "'\n";
        return 1;
    }
    UserDatabase db(user, *profile);
    db.load();
    if (db.allocateId(finger) < 0) {
        std::cerr << "Error: maximum of " << kMaxFingers << " enrolled fingers reached\n";
        return 1;
    }

    Transport transport(*profile);
    if (!transport.start()) {
        printStartFailure(profile);
        return 1;
    }

    std::cout << "Enrolling '" << finger << "' for user '" << user.username
              << "' (" << kStages << " touches required).\n";
    Frames taken;
    while (taken.size() < kStages && !g_stop.load()) {
        std::cout << "[" << (taken.size() + 1) << "/" << kStages << "] Place finger on power button...\n"
                  << std::flush;
        if (!waitForFingerState(transport, true, 30000)) {
            if (g_stop.load()) break;
            std::cout << "Timed out waiting for finger.\n";
            transport.stop();
            return 1;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(70));
        Gaokun3Frame frame{};
        bool usable = false;
        if (!transport.capture(&frame, &usable)) {
            std::cerr << "Capture failed.\n";
            transport.stop();
            return 1;
        }
        if (!usable) {
            std::cout << "Image unreadable; lift and press firmly.\n";
        } else {
            switch (checkEnrollFrame(frame, taken)) {
                case EnrollFrame::kTake:
                    taken.push_back(frame);
                    std::cout << "Captured stage " << taken.size() << "/" << kStages << ".\n";
                    break;
                case EnrollFrame::kPartial:
                    std::cout << "Partial/low-coverage press; lift and center finger.\n";
                    break;
                case EnrollFrame::kRepeat:
                    std::cout << "Too similar to previous press; shift finger angle slightly.\n";
                    break;
            }
        }
        if (taken.size() < kStages && !g_stop.load()) {
            std::cout << "Lift finger...\n" << std::flush;
            (void)waitForFingerState(transport, false, 15000);
        }
    }

    transport.stop();
    if (g_stop.load() || taken.size() < kStages) {
        std::cerr << "Enrollment cancelled.\n";
        return 1;
    }
    if (!db.upsertFinger(finger, std::move(taken))) {
        std::cerr << "Error: failed to save fingerprint template database.\n";
        return 1;
    }
    std::cout << "Enrollment completed for '" << finger << "'.\n";
    return 0;
}

int cmdVerify(const std::string& username) {
    const SensorProfile* profile = Transport::detect();
    if (!profile) {
        std::cerr << "Error: fingerprint sensor not detected\n";
        return 1;
    }
    UserIdentity user;
    if (!resolveUser(username, &user)) {
        std::cerr << "Error: unknown user '" << username << "'\n";
        return 1;
    }
    UserDatabase db(user, *profile);
    db.load();
    if (db.store().enrollments.empty()) {
        std::cerr << "No enrolled fingers for user '" << user.username << "'.\n";
        return 1;
    }
    prepare(db.store().enrollments);

    Transport transport(*profile);
    if (!transport.start()) {
        printStartFailure(profile);
        return 1;
    }

    std::cout << "Place any enrolled finger on the power button...\n" << std::flush;
    if (!waitForFingerState(transport, true, 30000)) {
        transport.stop();
        std::cerr << (g_stop.load() ? "Cancelled.\n" : "Timed out waiting for finger.\n");
        return 1;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(70));
    Gaokun3Frame frame{};
    bool usable = false;
    bool ok = transport.capture(&frame, &usable);
    transport.stop();
    if (!ok || !usable) {
        std::cerr << "Capture failed or poor quality.\n";
        return 2;
    }

    FrameFeatures probe(frame);
    float bestScore = -1.0f;
    float bestSingle = 0.0f;
    size_t bestIdx = 0;
    for (size_t i = 0; i < db.store().enrollments.size(); ++i) {
        float single = 0.0f;
        float s = score(probe, db.store().enrollments[i], &single, 4);
        if (s > bestScore) {
            bestScore = s;
            bestSingle = single;
            bestIdx = i;
        }
    }

    if (bestScore >= kMatchThreshold) {
        auto& matched = db.store().enrollments[bestIdx];
        std::cout << "MATCH: " << db.nameForId(matched.id)
                  << " (score=" << bestScore << ", threshold=" << kMatchThreshold << ")\n";
        if (shouldLearn(probe, matched, bestScore, bestSingle, 4)) {
            learn(matched, frame);
        }
        db.store().failures = 0;
        (void)db.save();
        return 0;
    }

    db.store().failures++;
    (void)db.save();
    std::cout << "NO MATCH (best score=" << bestScore
              << ", threshold=" << kMatchThreshold << ")\n";
    return 1;
}

int cmdDelete(const std::string& target, const std::string& username) {
    const SensorProfile* profile = Transport::detect();
    if (!profile) {
        std::cerr << "Error: fingerprint sensor not detected\n";
        return 1;
    }
    UserIdentity user;
    if (!resolveUser(username, &user)) {
        std::cerr << "Error: unknown user '" << username << "'\n";
        return 1;
    }
    UserDatabase db(user, *profile);
    if (!db.load()) {
        std::cerr << "Error: fingerprint template database is corrupted or unreadable.\n";
        return 1;
    }
    if (target == "all") {
        bool had = false;
        if (!db.clearAll(&had)) {
            std::cerr << "Error: failed to clear enrolled prints.\n";
            return 1;
        }
        if (!had) {
            std::cout << "No enrolled prints to delete.\n";
            return 0;
        }
        std::cout << "Deleted all enrolled prints for '" << user.username << "'.\n";
        return 0;
    }
    if (!db.removeFinger(target)) {
        std::cerr << "Finger '" << target << "' is not enrolled.\n";
        return 1;
    }
    std::cout << "Deleted '" << target << "' for '" << user.username << "'.\n";
    return 0;
}

void usage(const char* prog) {
    std::cerr << "Usage:\n"
              << "  " << prog << " detect\n"
              << "  " << prog << " status [user]\n"
              << "  " << prog << " list [user]\n"
              << "  " << prog << " enroll <finger-name> [user]\n"
              << "  " << prog << " verify [user]\n"
              << "  " << prog << " delete <finger-name|all> [user]\n";
}

}  // namespace

int main(int argc, char** argv) {
    struct sigaction sa {};
    sa.sa_handler = handleSignal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, nullptr);
    sigaction(SIGTERM, &sa, nullptr);

    if (argc < 2) {
        usage(argv[0]);
        return 1;
    }
    std::string cmd = argv[1];
    if (cmd == "detect") return cmdDetect();
    if (cmd == "status" || cmd == "list") {
        return cmdStatus(argc >= 3 ? argv[2] : "");
    }
    if (cmd == "enroll") {
        if (argc < 3) {
            usage(argv[0]);
            return 1;
        }
        return cmdEnroll(argv[2], argc >= 4 ? argv[3] : "");
    }
    if (cmd == "verify") {
        return cmdVerify(argc >= 3 ? argv[2] : "");
    }
    if (cmd == "delete") {
        if (argc < 3) {
            usage(argv[0]);
            return 1;
        }
        return cmdDelete(argv[2], argc >= 4 ? argv[3] : "");
    }
    usage(argv[0]);
    return 1;
}
