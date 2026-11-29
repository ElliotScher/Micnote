// Secrets: names, the file store (0600, atomic replace), the C ABI's
// callback store, and get-or-create.
#include "secrets/secrets.hpp"

#include <gtest/gtest.h>

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <map>
#include <random>
#include <string>
#include <vector>

namespace {

namespace fs = std::filesystem;
using micnote::secrets::FileSecrets;
using micnote::secrets::GetOrCreate;
using micnote::secrets::HostSecrets;
using micnote::secrets::SecretError;
using micnote::secrets::ValidName;

std::vector<std::byte> Bytes(std::size_t n, std::uint8_t v) {
  return std::vector<std::byte>(n, std::byte{v});
}

class SecretsTest : public ::testing::Test {
 public:
  SecretsTest() {
    std::random_device rd;
    dir_ = fs::temp_directory_path() / ("micnote-secrets-test-" + std::to_string(rd()));
  }
  SecretsTest(const SecretsTest &) = delete;
  SecretsTest &operator=(const SecretsTest &) = delete;
  SecretsTest(SecretsTest &&) = delete;
  SecretsTest &operator=(SecretsTest &&) = delete;
  ~SecretsTest() override {
    std::error_code ec;
    fs::remove_all(dir_, ec);
  }

 protected:
  [[nodiscard]] const fs::path &dir() const { return dir_; }

 private:
  fs::path dir_;
};

TEST(SecretNames, OnlyPlainRelativeNames) {
  EXPECT_TRUE(ValidName("db_key"));
  EXPECT_TRUE(ValidName("link_key/0102030405060708"));
  EXPECT_TRUE(ValidName("a-b.c"));
  EXPECT_TRUE(ValidName("Zz09_./-Aa"));
  EXPECT_FALSE(ValidName("~"));
  EXPECT_FALSE(ValidName("!"));
  EXPECT_FALSE(ValidName("["));
  EXPECT_FALSE(ValidName(":"));
  EXPECT_FALSE(ValidName(""));
  EXPECT_FALSE(ValidName("/etc/passwd"));
  EXPECT_FALSE(ValidName("../escape"));
  EXPECT_FALSE(ValidName("a/../b"));
  EXPECT_FALSE(ValidName("spa ce"));
  EXPECT_FALSE(ValidName(std::string(129, 'a')));
}

TEST_F(SecretsTest, FilesRoundTripOwnerOnly) {
  FileSecrets s(dir());
  EXPECT_EQ(s.Get("db_key").error(), SecretError::kNotFound);
  ASSERT_TRUE(s.Set("link_key/0102030405060708", Bytes(32, 7)));
  EXPECT_EQ(s.Get("link_key/0102030405060708").value(), Bytes(32, 7));
  ASSERT_TRUE(s.Set("link_key/0102030405060708", Bytes(32, 8)));
  EXPECT_EQ(s.Get("link_key/0102030405060708").value(), Bytes(32, 8));
#ifndef _WIN32
  const auto perms = fs::status(dir() / "link_key" / "0102030405060708").permissions();
  EXPECT_EQ(perms & (fs::perms::group_all | fs::perms::others_all), fs::perms::none);
#endif
  EXPECT_FALSE(fs::exists(dir() / "link_key" / "0102030405060708.tmp"));
}

TEST_F(SecretsTest, FileFailures) {
  FileSecrets s(dir());
  EXPECT_EQ(s.Get("../x").error(), SecretError::kBadName);
  EXPECT_EQ(s.Set("../x", Bytes(1, 1)).error(), SecretError::kBadName);
  EXPECT_EQ(s.Set("big", Bytes(5000, 1)).error(), SecretError::kCorrupt);

  // Too big on disk.
  fs::create_directories(dir());
  std::ofstream(dir() / "huge", std::ios::binary) << std::string(5000, 'x');
  EXPECT_EQ(s.Get("huge").error(), SecretError::kCorrupt);

  // A directory where the file would go: the rename fails.
  fs::create_directories(dir() / "taken" / "inner");
  EXPECT_EQ(s.Set("taken", Bytes(4, 1)).error(), SecretError::kIo);
  EXPECT_FALSE(fs::exists(dir() / "taken.tmp"));
  // The temporary can't be created: its directory is a file.
  std::ofstream(dir() / "file") << "x";
  EXPECT_EQ(s.Set("file/sub", Bytes(4, 1)).error(), SecretError::kIo);
}

TEST_F(SecretsTest, GetOrCreateMakesItOnceAndChecksItsSize) {
  FileSecrets s(dir());
  const auto a = GetOrCreate(s, "db_key", 32).value();
  EXPECT_EQ(a.size(), 32U);
  EXPECT_EQ(GetOrCreate(s, "db_key", 32).value(), a);
  EXPECT_EQ(GetOrCreate(s, "db_key", 16).error(), SecretError::kCorrupt);
  EXPECT_EQ(GetOrCreate(s, "../bad", 32).error(), SecretError::kBadName);
  // Can't store it: reported, nothing returned.
  std::ofstream(dir() / "blocker") << "x";
  EXPECT_EQ(GetOrCreate(s, "blocker/key", 32).error(), SecretError::kIo);
}

TEST(HostSecrets, HeldInMemoryAndChangesReported) {
  const std::vector<std::byte> one = {std::byte{1}};
  std::vector<std::string> changed;
  HostSecrets s({{"db_key", one}}, [&](const std::string &name) { changed.push_back(name); });
  EXPECT_EQ(s.Get("db_key").value(), one);
  EXPECT_EQ(s.Get("host.key").error(), SecretError::kNotFound);
  // Made on first use, and reported by name.
  const auto key = GetOrCreate(s, "host.key", 32).value();
  EXPECT_EQ(s.Get("host.key").value(), key);
  EXPECT_EQ(changed, std::vector<std::string>{"host.key"});
  ASSERT_TRUE(s.Set("host.key", one));
  EXPECT_EQ(s.Get("host.key").value(), one) << "replaced";
  ASSERT_TRUE(s.Remove("host.key"));
  EXPECT_EQ(s.Get("host.key").error(), SecretError::kNotFound);
  ASSERT_TRUE(s.Remove("host.key")) << "already gone is fine, and not reported";
  EXPECT_EQ(changed, (std::vector<std::string>{"host.key", "host.key", "host.key"}));
  for (const char *bad : {"..", "a/../b", ""}) {
    EXPECT_EQ(s.Get(bad).error(), SecretError::kBadName) << bad;
    EXPECT_EQ(s.Set(bad, one).error(), SecretError::kBadName) << bad;
    EXPECT_EQ(s.Remove(bad).error(), SecretError::kBadName) << bad;
  }
  // Without a listener, changes still apply.
  HostSecrets quiet({}, {});
  ASSERT_TRUE(quiet.Set("k", one));
  ASSERT_TRUE(quiet.Remove("k"));
}

}  // namespace
