#include "planner/diff.hpp"

#include <gtest/gtest.h>

#include <set>
#include <string>

namespace {

using micnote::planner::DiffLines;
using nlohmann::json;
using Lines = std::set<std::int64_t>;

TEST(Diff, HunkLines) {
  // Old lines 10-13 become new 10-14: 11 removed, 12 and 13 added.
  const std::string patch =
      "@@ -10,4 +10,5 @@ void f() {\n"
      " a\n"
      "-b\n"
      "+c\n"
      "+d\n"
      " e\n"
      " f\n"
      "\\ No newline at end of file\n"
      "@@ -40 +41,2 @@\n"
      " g\n"
      "+h";
  DiffLines out;
  micnote::planner::AddPatchLines("src/x.cpp", patch, out);
  EXPECT_EQ(out.at({"src/x.cpp", "LEFT"}), (Lines{10, 11, 12, 13, 40}));
  EXPECT_EQ(out.at({"src/x.cpp", "RIGHT"}), (Lines{10, 11, 12, 13, 14, 41, 42}));
}

TEST(Diff, NotHunks) {
  DiffLines out;
  // Lines before any hunk, and headers that aren't hunks, are skipped; so
  // is everything up to the next real header.
  micnote::planner::AddPatchLines("f",
                                  "diff --git a/f b/f\n"
                                  " stray\n"
                                  "@@ nonsense @@\n"
                                  " skipped\n"
                                  "@@ -1 @@\n"
                                  "@@ -1,x +1 @@\n"
                                  "@@ -1 +y @@\n"
                                  "@@ -1 ~1 @@\n"
                                  "@@ --1 +1 @@\n"
                                  "@@ -\n"
                                  "@@ \n"
                                  "@@ -1\n"
                                  "@@ -1x +1 @@\n"
                                  "@@ -3 +3,1 @@\n"
                                  "\n"
                                  "+new\n",
                                  out);
  EXPECT_FALSE(out.contains({"f", "LEFT"}));
  EXPECT_EQ(out.at({"f", "RIGHT"}), (Lines{3}));
  // After a good hunk, a bad header stops it.
  out.clear();
  micnote::planner::AddPatchLines("g", "@@ -1 +1 @@\n x\n@@ -9 @@\n y\n", out);
  EXPECT_EQ(out.at({"g", "LEFT"}), (Lines{1}));
}

TEST(Diff, FromTheContext) {
  const json context = {{"pr",
                         {{"files",
                           {{{"path", "a.txt"}, {"patch", "@@ -1 +1 @@\n-x\n+y"}},
                            {{"path", "big.bin"}},  // no patch
                            {{"path", 7}, {"patch", "@@ -1 +1 @@\n+z"}},
                            {{"patch", "@@ -1 +1 @@\n+z"}},
                            {{"path", "p"}, {"patch", 3}},
                            "not a file"}}}}};
  const DiffLines lines = micnote::planner::PrLines(context).value_or(DiffLines{});
  EXPECT_EQ(lines.size(), 2U);
  EXPECT_EQ(lines.at({"a.txt", "RIGHT"}), (Lines{1}));
  EXPECT_FALSE(micnote::planner::PrLines(json::object()));
  EXPECT_FALSE(micnote::planner::PrLines(json::array()));
  EXPECT_FALSE(micnote::planner::PrLines(json{{"pr", "x"}}));
  const auto empty = micnote::planner::PrLines(json{{"pr", json::object()}});
  EXPECT_TRUE(empty.has_value() && empty->empty());
  EXPECT_TRUE(micnote::planner::LinesOf(json("x")).empty());
}

}  // namespace
