#!/usr/bin/env bash
# 编译之前核对版本号和更新内容，不对就停。
# 在 main 和 hotfix/ 开头的分支上是发版，全部核对；在别的分支上是试编译，只看版本号的写法。
# 输出 tag（安装包的文件名用它）和 draft（编完建不建草稿）。
set -euo pipefail

fail() {
  echo "::error::$1"
  exit 1
}

finish() { # tag、draft、写在运行页面上的说明
  printf 'tag=%s\ndraft=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"
  printf '%s\n\n提交：%s\n' "$3" "$(git log -1 --format='%h %s')" >> "$GITHUB_STEP_SUMMARY"
  exit 0
}

# ── 版本号的写法 ──
line=$(sed -n 's/^version: *\([^[:space:]]*\).*/\1/p' pubspec.yaml)
# 安卓的构建号里每段占两位
[[ $line =~ ^([0-9]+\.[0-9]{1,2}\.[0-9]{1,2})(-[0-9A-Za-z.]+)?\+[0-9]+$ ]] ||
  fail "pubspec.yaml 的版本号「$line」写法不对，应该像 3.0.1+99 或 3.1.0-beta.1+99，后两段最多两位数"
number=${BASH_REMATCH[1]}
tag=v$number${BASH_REMATCH[2]}

case $GITHUB_REF_NAME in
  main) ;;
  hotfix/*)
    # 流程文件和 main 不一样的提交，GitHub 不让流程给它建发布
    git fetch -q --depth 1 origin main
    git diff --quiet FETCH_HEAD HEAD -- .github/workflows ||
      fail "流程文件和 main 上的不一样。先运行 git checkout origin/main -- .github/workflows，提交并推送后再试"
    ;;
  *) finish "v$number-test.${GITHUB_SHA::7}" false "试编译 $tag，不建草稿。安装包在这一页最下面的 Artifacts 里。" ;;
esac

# ── 版本号比已经发过的都新 ──
tags=$(git ls-remote --tags --refs origin | sed 's|.*refs/tags/||')
grep -qxF "$tag" <<< "$tags" && fail "$tag 已经发过了，先改 pubspec.yaml 里的版本号"
last=$(grep -xE 'v[0-9]+\.[0-9]+\.[0-9]+' <<< "$tags" | sort -V | tail -1)
[ "$(printf '%s\n' "$last" "v$number" | sort -V | tail -1)" != "$last" ] ||
  fail "版本号 $number 没有比上一个正式版 $last 新"

# ── 更新内容换过了：第一个 --- 之前的部分，应用里显示的也是它 ──
file=assets/changelog/CHANGELOG.md
grep -q '^---' $file || fail "$file 里没有 --- 这一行，它把更新内容和下载提示隔开"
notes=$(sed '/^---/,$d' $file)
grep -qE '^[^#[:space:]]' <<< "$notes" || fail "$file 里没有写更新内容"
git fetch -q --depth 1 origin "refs/tags/$last:refs/tags/$last"
[ "$notes" != "$(git show "$last:$file" | sed '/^---/,$d')" ] || fail "$file 还是 $last 的更新内容"

finish "$tag" true "发版 $tag。全部通过后会建一个草稿，由你公开。"
