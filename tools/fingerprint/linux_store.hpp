// SPDX-License-Identifier: Apache-2.0
#pragma once

#include "Core.h"

#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <utility>
#include <vector>

namespace gaokun3::linux_fp {

inline constexpr const char* kStateRoot = "/var/lib/gaokun3-fp";
inline constexpr uint32_t kMaxFailsBeforeTimed = 5;

inline const std::array<const char*, 10> kStandardFingers = {
    "left-thumb",
    "left-index-finger",
    "left-middle-finger",
    "left-ring-finger",
    "left-little-finger",
    "right-thumb",
    "right-index-finger",
    "right-middle-finger",
    "right-ring-finger",
    "right-little-finger",
};

inline bool isValidFingerName(const std::string& name) {
    return std::find(kStandardFingers.begin(), kStandardFingers.end(), name) !=
           kStandardFingers.end();
}

struct UserIdentity {
    std::string username;
    uid_t uid = static_cast<uid_t>(-1);
    gid_t gid = static_cast<gid_t>(-1);
};

inline bool resolveUser(const std::string& username, UserIdentity* out) {
    if (!out) return false;
    struct passwd pwd {};
    struct passwd* res = nullptr;
    std::vector<char> buf(4096);
    if (username.empty()) {
        uid_t uid = getuid();
        while (getpwuid_r(uid, &pwd, buf.data(), buf.size(), &res) == ERANGE) {
            buf.resize(buf.size() * 2);
        }
    } else {
        while (getpwnam_r(username.c_str(), &pwd, buf.data(), buf.size(), &res) == ERANGE) {
            buf.resize(buf.size() * 2);
        }
    }
    if (!res) return false;
    out->username = res->pw_name;
    out->uid = res->pw_uid;
    out->gid = res->pw_gid;
    return true;
}

inline bool resolveUid(uid_t uid, UserIdentity* out) {
    if (!out) return false;
    struct passwd pwd {};
    struct passwd* res = nullptr;
    std::vector<char> buf(4096);
    while (getpwuid_r(uid, &pwd, buf.data(), buf.size(), &res) == ERANGE) {
        buf.resize(buf.size() * 2);
    }
    if (!res) return false;
    out->username = res->pw_name;
    out->uid = res->pw_uid;
    out->gid = res->pw_gid;
    return true;
}

class UserDatabase {
  public:
    UserDatabase(const UserIdentity& user, const SensorProfile& profile)
        : user_(user),
          dir_(std::string(kStateRoot) + "/" + std::to_string(user.uid)),
          dbPath_(dir_ + "/gaokun3-templates.db"),
          mapPath_(dir_ + "/fingers.map"),
          store_(dbPath_, profile) {}

    bool load() {
        ensureDirs();
        if (!store_.load()) return false;
        loadMap();
        reconcile();
        return true;
    }

    bool save() {
        if (!ensureDirs()) return false;
        reconcile();
        if (!store_.save()) return false;
        return saveMap();
    }

    std::vector<std::string> enrolledFingerNames() const {
        std::vector<std::string> names;
        for (const auto& e : store_.enrollments) {
            auto it = idToName_.find(e.id);
            if (it != idToName_.end()) {
                names.push_back(it->second);
            } else {
                names.push_back("finger-" + std::to_string(e.id));
            }
        }
        return names;
    }

    int32_t idForFinger(const std::string& name) const {
        for (const auto& kv : idToName_) {
            if (kv.second == name) return kv.first;
        }
        return -1;
    }

    std::string nameForId(int32_t id) const {
        auto it = idToName_.find(id);
        if (it != idToName_.end()) return it->second;
        return "finger-" + std::to_string(id);
    }

    // Allocates an ID for a new or replaced finger name (in 1..kMaxFingers).
    // Returns -1 if kMaxFingers are already enrolled under different names.
    int32_t allocateId(const std::string& name) const {
        int32_t existing = idForFinger(name);
        if (existing > 0) return existing;
        for (int32_t candidate = 1; candidate <= static_cast<int32_t>(kMaxFingers); ++candidate) {
            bool used = false;
            for (const auto& e : store_.enrollments) {
                if (e.id == candidate) {
                    used = true;
                    break;
                }
            }
            if (!used) return candidate;
        }
        return -1;
    }

    bool upsertFinger(const std::string& name, Frames frames) {
        int32_t id = allocateId(name);
        if (id <= 0) return false;
        auto it = std::find_if(store_.enrollments.begin(), store_.enrollments.end(),
                               [id](const Enrollment& e) { return e.id == id; });
        if (it != store_.enrollments.end()) {
            it->frames = std::move(frames);
            it->features.reset();
        } else {
            Enrollment e;
            e.id = id;
            e.frames = std::move(frames);
            store_.enrollments.push_back(std::move(e));
        }
        idToName_[id] = name;
        store_.authenticatorId = randomId();
        return save();
    }

    bool removeFinger(const std::string& name) {
        int32_t id = idForFinger(name);
        if (id <= 0) return false;
        auto before = store_.enrollments.size();
        store_.enrollments.erase(
            std::remove_if(store_.enrollments.begin(), store_.enrollments.end(),
                           [id](const Enrollment& e) { return e.id == id; }),
            store_.enrollments.end());
        idToName_.erase(id);
        if (store_.enrollments.empty()) store_.authenticatorId = 0;
        if (store_.enrollments.size() == before) return false;
        return save();
    }

    bool clearAll(bool* hadPrints = nullptr) {
        bool had = !store_.enrollments.empty() || !idToName_.empty();
        if (hadPrints) *hadPrints = had;
        store_.enrollments.clear();
        idToName_.clear();
        store_.authenticatorId = 0;
        store_.failures = 0;
        if (!had) return true;
        return save();
    }

    Store& store() { return store_; }
    const Store& store() const { return store_; }
    const UserIdentity& user() const { return user_; }

  private:
    bool ensureDirs() const {
        std::error_code ec;
        std::filesystem::create_directories(kStateRoot, ec);
        chmod(kStateRoot, 0700);
        std::filesystem::create_directories(dir_, ec);
        chmod(dir_.c_str(), 0700);
        return !ec;
    }

    void loadMap() {
        idToName_.clear();
        std::ifstream in(mapPath_);
        if (!in.is_open()) return;
        std::string line;
        while (std::getline(in, line)) {
            std::istringstream iss(line);
            int32_t id = 0;
            std::string name;
            if ((iss >> id >> name) && id > 0 && !name.empty()) {
                idToName_[id] = name;
            }
        }
    }

    void reconcile() {
        std::map<int32_t, std::string> cleaned;
        for (const auto& e : store_.enrollments) {
            auto it = idToName_.find(e.id);
            if (it != idToName_.end()) {
                cleaned[e.id] = it->second;
            } else {
                cleaned[e.id] = "finger-" + std::to_string(e.id);
            }
        }
        idToName_.swap(cleaned);
    }

    bool saveMap() const {
        std::string tmp = mapPath_ + ".tmp";
        int fd = open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (fd < 0) return false;
        std::ostringstream oss;
        for (const auto& kv : idToName_) {
            oss << kv.first << " " << kv.second << "\n";
        }
        std::string data = oss.str();
        size_t written = 0;
        while (written < data.size()) {
            ssize_t n = write(fd, data.data() + written, data.size() - written);
            if (n < 0) {
                if (errno == EINTR) continue;
                close(fd);
                unlink(tmp.c_str());
                return false;
            }
            written += static_cast<size_t>(n);
        }
        if (fsync(fd) != 0) {
            close(fd);
            unlink(tmp.c_str());
            return false;
        }
        close(fd);
        if (rename(tmp.c_str(), mapPath_.c_str()) != 0) {
            unlink(tmp.c_str());
            return false;
        }
        return true;
    }

    UserIdentity user_;
    std::string dir_;
    std::string dbPath_;
    std::string mapPath_;
    Store store_;
    std::map<int32_t, std::string> idToName_;
};

}  // namespace gaokun3::linux_fp
