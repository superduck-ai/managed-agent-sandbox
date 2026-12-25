#!/usr/bin/env bash
# 镜像内运行时合同验证器。
# 在构建后的容器内执行，验证所有运行时、工具链、账号布局和包管理器配置。

set -euo pipefail

fail() {
  printf 'sandbox contract failed: %s\n' "$*" >&2
  exit 1
}

# ── 断言工具函数 ──────────────────────────────────────────────

assert_output_contains() {
  local expected="$1"
  shift
  local output

  output="$("$@" 2>&1)" || fail "command failed: $*"
  grep -Fq "$expected" <<<"$output" || fail "$* output does not contain $expected: $output"
}

assert_output_equals() {
  local expected="$1"
  shift
  local output

  output="$("$@" 2>&1)" || fail "command failed: $*"
  [[ "$output" == "$expected" ]] || fail "$* output is not exactly $expected: $output"
}

assert_environment_manager_help_flags() {
  local subcommand="$1"
  shift
  local flag help_output

  help_output="$(/usr/local/bin/environment-manager "$subcommand" --help 2>&1)" || \
    fail "environment-manager $subcommand help failed"
  for flag in "$@"; do
    grep -Fq -- "$flag" <<<"$help_output" || \
      fail "environment-manager $subcommand is missing $flag"
  done
}

assert_command() {
  command -v "$1" >/dev/null 2>&1 || fail "missing command: $1"
}

assert_absent() {
  if command -v "$1" >/dev/null 2>&1; then
    fail "excluded command is installed: $1"
  fi
}

assert_writable_dir() {
  local dir="$1"
  local probe="$dir/.oma-sandbox-contract-$$"

  [[ -d "$dir" ]] || fail "missing directory: $dir"
  : >"$probe" || fail "directory is not writable: $dir"
  rm -f "$probe" || fail "cannot clean write probe: $probe"
}

# ── Cargo 编译验证 ────────────────────────────────────────────

assert_cargo_builds() {
  local output probe_dir
  probe_dir="$(mktemp -d)"
  mkdir -p "$probe_dir/src"
  printf '%s\n' \
    '[package]' \
    'name = "oma-sandbox-linker-probe"' \
    'version = "0.1.0"' \
    'edition = "2024"' \
    >"$probe_dir/Cargo.toml"
  printf '%s\n' 'fn main() { println!("cargo-linker-ok"); }' >"$probe_dir/src/main.rs"

  output="$(cd "$probe_dir" && cargo run --quiet 2>&1)" || {
    rm -rf "$probe_dir"
    fail "Cargo cannot compile and link a minimal project: $output"
  }
  rm -rf "$probe_dir"
  [[ "$output" == 'cargo-linker-ok' ]] || fail "Cargo probe returned unexpected output: $output"
}

# ── 包管理器镜像源验证 ──────────────────────────────────────

# 验证 Yarn 只请求 npmmirror，不请求官方源。
assert_yarn_uses_npmmirror() {
  local output probe_dir
  probe_dir="$(mktemp -d)"
  printf '%s\n' '{"name":"oma-yarn-registry-probe","version":"1.0.0"}' >"$probe_dir/package.json"

  output="$(cd "$probe_dir" && YARN_CACHE_FOLDER="$probe_dir/cache" \
    yarn add is-number@7.0.0 --ignore-scripts --non-interactive --verbose 2>&1)" || {
    rm -rf "$probe_dir"
    fail "Yarn registry probe failed: $output"
  }
  rm -rf "$probe_dir"
  grep -Fq 'https://registry.npmmirror.com/' <<<"$output" || fail "Yarn did not request npmmirror"
  ! grep -Fq 'https://registry.yarnpkg.com/' <<<"$output" || fail "Yarn requested registry.yarnpkg.com"
  ! grep -Fq 'https://registry.npmjs.org/' <<<"$output" || fail "Yarn requested registry.npmjs.org"
}

# 验证 Bun 只请求 npmmirror，不请求官方源。
assert_bun_uses_npmmirror() {
  local output probe_dir
  probe_dir="$(mktemp -d)"
  printf '%s\n' '{"dependencies":{"is-number":"7.0.0"}}' >"$probe_dir/package.json"

  output="$(cd "$probe_dir" && BUN_INSTALL_CACHE_DIR="$probe_dir/cache" \
    bun install --ignore-scripts --verbose 2>&1)" || {
    rm -rf "$probe_dir"
    fail "Bun registry probe failed: $output"
  }
  rm -rf "$probe_dir"
  grep -Fq 'https://registry.npmmirror.com/' <<<"$output" || fail "Bun did not request npmmirror"
  ! grep -Fq 'https://registry.npmjs.org/' <<<"$output" || fail "Bun requested registry.npmjs.org"
}

# 验证 Bundler 只请求腾讯云镜像，不请求 rubygems.org。
assert_bundler_uses_mirror() {
  local output probe_dir
  probe_dir="$(mktemp -d)"
  printf '%s\n' 'source "https://rubygems.org"' 'gem "rake", "13.2.1"' >"$probe_dir/Gemfile"

  output="$(cd "$probe_dir" && BUNDLE_APP_CONFIG="$probe_dir/app-config" \
    BUNDLE_PATH="$probe_dir/vendor" bundle lock --verbose 2>&1)" || {
    rm -rf "$probe_dir"
    fail "Bundler mirror probe failed: $output"
  }
  rm -rf "$probe_dir"
  grep -Fq 'HTTP GET https://mirrors.cloud.tencent.com/rubygems/' <<<"$output" || \
    fail "Bundler did not request the configured mirror"
  ! grep -Fq 'HTTP GET https://rubygems.org/' <<<"$output" || fail "Bundler requested rubygems.org"
}

# ── Environment Manager 集成验证 ──────────────────────────────

# 通过一个 v1 Manifest 真实安装 apt、cargo、gem、go、npm、pip 包，
# 验证每个安装结果在约定路径可见。
assert_environment_manager_provisions_packages() {
  local probe_dir stdout_file stderr_file
  probe_dir="$(mktemp -d)"
  stdout_file="$probe_dir/stdout"
  stderr_file="$probe_dir/stderr"

  if ! /usr/local/bin/environment-manager provision-packages --protocol v1 --stdin \
    >"$stdout_file" 2>"$stderr_file" <<'JSON'
{"version":1,"packages":{"type":"packages","apt":["shellcheck"],"cargo":["ripgrep@14.1.1"],"gem":["rake:13.2.1"],"go":["golang.org/x/tools/cmd/stringer@v0.35.0"],"npm":["is-number@7.0.0"],"pip":["six==1.17.0"]}}
JSON
  then
    fail "environment-manager provision-packages failed: stdout=$(<"$stdout_file") stderr=$(<"$stderr_file")"
  fi

  [[ "$(wc -l <"$stdout_file")" -eq 1 ]] || fail "provision-packages stdout is not one JSON line"
  [[ ! -s "$stderr_file" ]] || fail "provision-packages wrote stderr: $(<"$stderr_file")"
  jq -e '
    .version == 1 and
    .status == "succeeded" and
    .package_count == 6 and
    (.duration_ms | type == "number" and . >= 0) and
    (keys | sort == ["duration_ms", "package_count", "status", "version"])
  ' "$stdout_file" >/dev/null || fail "provision-packages returned an invalid success result: $(<"$stdout_file")"

  assert_command shellcheck
  [[ -x /home/user/.cargo/bin/rg ]] || fail "cargo package is not visible"
  gem list --local --exact rake --version 13.2.1 | grep -Fq 'rake (13.2.1)' || fail "gem package is not visible"
  [[ -x /home/user/go/bin/stringer ]] || fail "go package is not visible"
  node -e 'require("is-number")' || fail "npm package is not visible"
  python -c 'import six; assert six.__version__ == "1.17.0"' || fail "pip package is not visible"

  rm -rf "$probe_dir"
}

# 验证 Environment Manager 在首个包管理器失败后立即停止，不执行后续管理器。
assert_environment_manager_stops_after_first_failure() {
  local process_exit_code probe_dir stderr_file stdout_file
  local npm_marker=/home/claude/.npm-global/lib/node_modules/is-odd
  probe_dir="$(mktemp -d)"
  stdout_file="$probe_dir/stdout"
  stderr_file="$probe_dir/stderr"

  [[ ! -e "$npm_marker" ]] || fail "first-failure npm marker already exists"
  if /usr/local/bin/environment-manager provision-packages --protocol v1 --stdin \
    >"$stdout_file" 2>"$stderr_file" <<'JSON'
{"version":1,"packages":{"type":"packages","apt":["oma-sandbox-contract-intentionally-missing-package-7f4d9a"],"npm":["is-odd@3.0.1"]}}
JSON
  then
    fail "environment-manager accepted an intentionally missing apt package"
  else
    process_exit_code=$?
  fi

  [[ "$process_exit_code" -eq 10 ]] || \
    fail "first Package Manager failure exited $process_exit_code instead of 10"
  [[ "$(wc -l <"$stdout_file")" -eq 1 ]] || fail "failed provision-packages stdout is not one JSON line"
  jq -e '
    .version == 1 and
    .status == "failed" and
    .category == "package_manager" and
    .manager == "apt" and
    .stage == "install" and
    .package_count == 2 and
    (.duration_ms | type == "number" and . >= 0) and
    (.exit_code | type == "number" and . > 0) and
    (keys | sort == ["category", "duration_ms", "exit_code", "manager", "package_count", "stage", "status", "version"])
  ' "$stdout_file" >/dev/null || fail "provision-packages returned an invalid failure result: $(<"$stdout_file")"
  ! grep -Fq 'oma-sandbox-contract-intentionally-missing-package-7f4d9a' "$stderr_file" || \
    fail "provision-packages stderr leaked the failed apt spec"
  ! grep -Fq 'is-odd@3.0.1' "$stderr_file" || fail "provision-packages stderr leaked the skipped npm spec"
  [[ ! -e "$npm_marker" ]] || fail "npm ran after the apt failure"

  rm -rf "$probe_dir"
}

# ── 架构解析 ──────────────────────────────────────────────────
#
# 从构建 wrapper 使用的同一张构建矩阵中识别当前镜像的架构：
# 用 uname -m 与每个架构的 UNAME_MACHINE 匹配。
# 然后将所有 SANDBOX_ARCH_VARS 条目从 <NAME>_<ARCH> 解析为 <NAME>，
# 使后续合同只读取普通名字，不可能用一种架构的值验证另一种架构的镜像。

VERSIONS_FILE=/etc/oma-sandbox-versions.env
[[ -r "$VERSIONS_FILE" ]] || fail "missing image version contract: $VERSIONS_FILE"
# shellcheck source=/dev/null
source "$VERSIONS_FILE"

SANDBOX_ARCH=""
for platform in $SANDBOX_PLATFORMS; do
  candidate_arch="${platform#linux/}"
  candidate_suffix="$(printf '%s' "$candidate_arch" | tr '[:lower:]' '[:upper:]')"
  candidate_machine_name="UNAME_MACHINE_${candidate_suffix}"
  if [[ "${!candidate_machine_name:-}" == "$(uname -m)" ]]; then
    SANDBOX_ARCH="$candidate_arch"
    SANDBOX_ARCH_SUFFIX="$candidate_suffix"
    break
  fi
done
[[ -n "$SANDBOX_ARCH" ]] || \
  fail "running machine $(uname -m) is not an architecture in SANDBOX_PLATFORMS: $SANDBOX_PLATFORMS"

for name in $SANDBOX_ARCH_VARS; do
  source_name="${name}_${SANDBOX_ARCH_SUFFIX}"
  [[ -n "${!source_name+set}" ]] || fail "image version contract does not define $source_name"
  printf -v "$name" '%s' "${!source_name}"
done
unset platform candidate_arch candidate_suffix candidate_machine_name name source_name

SANDBOX_PLATFORM="linux/${SANDBOX_ARCH}"
[[ "$(uname -m)" == "$UNAME_MACHINE" ]] || \
  fail "machine $(uname -m) does not match $SANDBOX_PLATFORM (expected $UNAME_MACHINE)"

# ── envd ──────────────────────────────────────────────────────

[[ -x /usr/bin/envd ]] || fail "envd is missing or not executable"
assert_output_equals "${ENVD_VERSION}" /usr/bin/envd -version
assert_output_equals "${ENVD_SHA256}  /usr/bin/envd" sha256sum /usr/bin/envd

# ── 用户模型 ──────────────────────────────────────────────────

[[ "$(id -un)" == "root" ]] || fail "default user is not root"
[[ "$(id -u)" == "0" ]] || fail "root UID is not 0"
[[ "$(id -gn)" == "root" ]] || fail "root primary group is not root"
[[ "$(id -g)" == "0" ]] || fail "root GID is not 0"
[[ "$HOME" == "/root" ]] || fail "HOME is not /root"
[[ "$PWD" == "/home/user" ]] || fail "workdir is not /home/user"
[[ "$(stat -c '%U:%G' /root/.claude)" == "root:root" ]] || fail "/root/.claude ownership is invalid"
[[ "$(stat -c '%a' /root/.claude)" == "700" ]] || fail "/root/.claude mode is invalid"
[[ "$(stat -c '%U:%G' /root/.claude.json)" == "root:root" ]] || fail "/root/.claude.json ownership is invalid"
[[ "$(stat -c '%a' /root/.claude.json)" == "600" ]] || fail "/root/.claude.json mode is invalid"
assert_output_equals '{}' cat /root/.claude.json
assert_writable_dir /root/.claude
sudo -n true || fail "passwordless sudo is unavailable"

# user 账号（UID 1000）
user_passwd_record="$(getent passwd user)"
IFS=: read -r user_name _user_password user_uid user_gid _user_gecos user_home user_shell <<<"$user_passwd_record"
[[ "$user_name" == "user" ]] || fail "user account name is not user"
[[ "$user_uid" == "1000" ]] || fail "user account UID is not 1000"
[[ "$user_gid" == "1000" ]] || fail "user account GID is not 1000"
[[ "$user_home" == "/home/user" ]] || fail "user account home is not /home/user"
[[ "$user_shell" == "/bin/bash" ]] || fail "user account shell is not /bin/bash"

# claude 兼容账号（UID 1001）
assert_output_equals 'claude:x:1001:1001::/home/claude:/bin/bash' getent passwd claude
assert_output_equals 'claude:x:1001:user' getent group claude
assert_output_equals 'user:x:1000:claude' getent group user
[[ "$(stat -c '%U:%G' /home/claude)" == "claude:claude" ]] || fail "/home/claude ownership is invalid"
[[ "$(stat -c '%a' /home/claude)" == "2770" ]] || fail "/home/claude mode is invalid"
[[ "$(stat -c '%a' /home/user)" == "2770" ]] || fail "/home/user mode is invalid"

# ── 环境变量 ──────────────────────────────────────────────────

[[ "$PIP_ROOT_USER_ACTION" == "ignore" ]] || fail "PIP_ROOT_USER_ACTION is not ignore"
[[ "$PIP_CACHE_DIR" == "/home/claude/.cache/pip" ]] || fail "PIP_CACHE_DIR is not Claude-compatible"
[[ "$PIP_CONFIG_FILE" == "/etc/pip.conf" ]] || fail "PIP_CONFIG_FILE is not the shared pip config"
[[ "$PYTHONUNBUFFERED" == "1" ]] || fail "PYTHONUNBUFFERED is not enabled"
[[ "$IS_SANDBOX" == "yes" ]] || fail "IS_SANDBOX is not enabled"
[[ "$BUN_CONFIG_REGISTRY" == "https://registry.npmmirror.com" ]] || fail "Bun registry is not npmmirror"
[[ "$NODE_PATH" == "/home/claude/.npm-global/lib/node_modules" ]] || fail "NODE_PATH is not Claude-compatible"
[[ "$GEMRC" == "/home/user/.gemrc" ]] || fail "GEMRC does not use the shared configuration"
[[ "$BUNDLE_USER_CONFIG" == "/home/user/.bundle/config" ]] || fail "Bundler does not use the shared configuration"
[[ "$MAVEN_ARGS" == "-s /home/user/.m2/settings.xml" ]] || fail "MAVEN_ARGS does not use the shared settings"
[[ "$GRADLE_USER_HOME" == "/home/user/.gradle" ]] || fail "GRADLE_USER_HOME does not use the shared configuration"
[[ "$COMPOSER_HOME" == "/home/user/.config/composer" ]] || fail "COMPOSER_HOME does not use the shared configuration"
[[ ":$PATH:" == *":/home/claude/.npm-global/bin:"* ]] || fail "Claude npm-global bin is not on PATH"
[[ ":$PATH:" == *":/home/claude/.local/bin:"* ]] || fail "Claude local bin is not on PATH"

# ── 共享目录可写性 ────────────────────────────────────────────

for shared_dir in \
  /home/claude/.cache/pip \
  /home/claude/.claude \
  /home/claude/.local/bin \
  /home/claude/.npm \
  /home/claude/.npm-global/bin \
  /home/claude/.npm-global/lib/node_modules \
  /home/claude/project; do
  assert_writable_dir "$shared_dir"
done

# ── user 和 claude 账号功能验证 ──────────────────────────────

sudo -n -H -u user bash -lc '
  set -e
  [[ "$HOME" == "/home/user" ]]
  cd "$HOME"
  [[ "$PWD" == "/home/user" ]]
  [[ "$PIP_CACHE_DIR" == "/home/claude/.cache/pip" ]]
  [[ "$BUN_CONFIG_REGISTRY" == "https://registry.npmmirror.com" ]]
  [[ "$NODE_PATH" == "/home/claude/.npm-global/lib/node_modules" ]]
  [[ "$BUNDLE_USER_CONFIG" == "/home/user/.bundle/config" ]]
  for dir in /home/claude/.cache/pip /home/claude/.claude /home/claude/.local/bin /home/claude/.npm /home/claude/.npm-global/bin /home/claude/.npm-global/lib/node_modules /home/claude/project; do
    probe="$dir/.oma-sandbox-contract-user-$$"
    : >"$probe"
    rm -f "$probe"
  done
  sudo -n true
' || fail "user account contract failed"

sudo -n -H -u claude bash -lc '
  set -e
  [[ "$HOME" == "/home/claude" ]]
  cd "$HOME"
  [[ "$PWD" == "/home/claude" ]]
  [[ "$PIP_CACHE_DIR" == "/home/claude/.cache/pip" ]]
  [[ "$BUN_CONFIG_REGISTRY" == "https://registry.npmmirror.com" ]]
  [[ "$NODE_PATH" == "/home/claude/.npm-global/lib/node_modules" ]]
  [[ "$BUNDLE_USER_CONFIG" == "/home/user/.bundle/config" ]]
  [[ -w /home/user ]]
  for dir in .cache/pip .claude .local/bin .npm .npm-global/bin .npm-global/lib/node_modules project; do
    probe="$HOME/$dir/.oma-sandbox-contract-claude-$$"
    : >"$probe"
    rm -f "$probe"
  done
  sudo -n true
' || fail "claude account contract failed"

# ── 运行时版本 ────────────────────────────────────────────────

assert_output_contains "Python ${PYTHON_VERSION}" python --version
assert_output_contains 'pip ' python -m pip --version
python -c 'import bz2, ctypes, lzma, sqlite3, ssl; assert ssl.OPENSSL_VERSION; assert sqlite3.connect(":memory:").execute("select 1").fetchone() == (1,)'
assert_output_contains "uv ${UV_VERSION}" uv --version
assert_output_contains "${MISE_VERSION}" mise --version
[[ "$MISE_DATA_DIR" == /opt/mise ]] || fail "MISE_DATA_DIR must be /opt/mise: ${MISE_DATA_DIR:-<unset>}"
mise_installed="$(mise ls --installed --no-header)" || fail "mise ls failed"
[[ -z "$mise_installed" ]] || fail "mise must not preinstall any tool: $mise_installed"
unset mise_installed
assert_output_contains "v${NODE_VERSION}" node --version
assert_output_contains "${YARN_VERSION}" yarn --version
assert_output_contains "${PNPM_VERSION}" pnpm --version
assert_output_equals '/home/claude/.npm-global' npm config get prefix
assert_output_equals '/home/claude/.npm' npm config get cache
assert_output_equals 'https://registry.npmmirror.com' npm config get registry
assert_output_equals 'https://registry.npmmirror.com' pnpm config get registry
assert_output_contains "go${GO_VERSION}" go version
assert_output_contains "${JAVA_VERSION%%+*}" java -version
assert_output_contains "Apache Maven ${MAVEN_VERSION}" mvn --version
assert_output_contains "Gradle ${GRADLE_VERSION}" gradle --version
assert_output_contains "PHP ${PHP_VERSION}" php --version
assert_output_contains "Composer version ${COMPOSER_VERSION}" composer --version
assert_output_contains "${GCC_VERSION}" gcc --version
assert_output_contains "${GCC_VERSION}" cc --version
assert_output_contains "${GCC_VERSION}" g++ --version
assert_output_contains "${GCC_VERSION}" c++ --version
assert_output_contains 'cmake version ' cmake --version
assert_output_contains "${BUN_VERSION}" bun --version
assert_output_contains "rustc ${RUST_VERSION}" rustc --version
assert_output_contains "cargo ${RUST_VERSION}" cargo --version
assert_output_contains 'rustfmt ' rustfmt --version
assert_output_contains 'rustfmt ' cargo fmt --version
assert_output_contains 'clippy ' cargo clippy --version
assert_output_contains 'rust-analyzer ' rust-analyzer --version

# Rust LLVM tools
rust_sysroot="$(rustc --print sysroot)"
for llvm_tool in llvm-cov llvm-profdata; do
  [[ -x "$rust_sysroot/lib/rustlib/${RUST_TARGET}/bin/$llvm_tool" ]] || fail "missing Rust LLVM tool: $llvm_tool"
  "$rust_sysroot/lib/rustlib/${RUST_TARGET}/bin/$llvm_tool" --version >/dev/null || fail "Rust LLVM tool failed to load: $llvm_tool"
done

# Cargo 实际编译链接测试
assert_cargo_builds

# Ruby
assert_output_contains "ruby ${RUBY_VERSION}" ruby --version
ruby -ropenssl -rpsych -rzlib -rfiddle -e 'abort "Ruby native extensions failed" unless Zlib.inflate(Zlib.deflate("sandbox")) == "sandbox"'
assert_command gem
assert_command bundle
assert_output_contains 'https://mirrors.cloud.tencent.com/rubygems/' gem sources --list
assert_output_contains 'https://mirrors.cloud.tencent.com/rubygems/' bundle config get mirror.https://rubygems.org
if grep -Fq 'FALLBACK_TIMEOUT' "$BUNDLE_USER_CONFIG"; then
  fail "Bundler mirror fallback must not be configured"
fi

# Claude Code
[[ -L /usr/local/bin/claude ]] || fail "claude command is not a compatibility symlink"
assert_output_equals '/opt/claude-code/bin/claude' readlink /usr/local/bin/claude
assert_output_equals "${CLAUDE_PATCHED_SHA256}  /opt/claude-code/bin/claude" sha256sum /opt/claude-code/bin/claude
assert_output_equals "${CLAUDE_VERSION} (Claude Code)" claude --version
assert_output_equals "${CLAUDE_VERSION} (Claude Code)" /opt/claude-code/bin/claude --version
assert_output_equals "${CLAUDE_VERSION} (Claude Code)" sudo -n -H -u user claude --version
assert_output_equals "${CLAUDE_VERSION} (Claude Code)" sudo -n -H -u claude /opt/claude-code/bin/claude --version

# ── Environment Manager 和 rclone-filestore ──────────────────

[[ -x /opt/env-runner/environment-manager ]] || fail "environment-manager payload is not executable"
[[ -L /usr/local/bin/environment-manager ]] || fail "environment-manager command is not a compatibility symlink"
assert_output_equals '/opt/env-runner/environment-manager' readlink /usr/local/bin/environment-manager
assert_output_contains "environment-runner ${ENVIRONMENT_MANAGER_VERSION}" /usr/local/bin/environment-manager --version
assert_output_contains "environment-runner ${ENVIRONMENT_MANAGER_VERSION}" sudo -n -H -u claude /usr/local/bin/environment-manager --version
[[ -x /opt/rclone/rclone-filestore ]] || fail "rclone-filestore payload is not executable"
assert_output_equals \
  "${RCLONE_FILESTORE_SHA256}  /opt/rclone/rclone-filestore" \
  sha256sum /opt/rclone/rclone-filestore
assert_environment_manager_help_flags task-run \
  --session --session-mode --local-testing --claude-agent-version --claude-path
assert_environment_manager_help_flags provision-packages --protocol --stdin
assert_environment_manager_provisions_packages
assert_environment_manager_stops_after_first_failure

# ── 常用命令和工具 ────────────────────────────────────────────

for command_name in cc c++ make sqlite3 psql redis-cli git curl wget jq tar zip unzip ssh scp tmux screen rg tree htop sed awk grep vim nano diff patch docker; do
  assert_command "$command_name"
done

# ── 包管理器镜像源配置 ──────────────────────────────────────

grep -Fxq "URIs: ${APT_RUNTIME_MIRROR}" /etc/apt/sources.list.d/ubuntu.sources || \
  fail "APT runtime mirror does not match $SANDBOX_PLATFORM: $APT_RUNTIME_MIRROR"
grep -Fq 'https://mirrors.aliyun.com/pypi/simple/' /etc/pip.conf || fail "pip does not use Aliyun"
grep -Fxq "index-url = $UV_DEFAULT_INDEX" "$PIP_CONFIG_FILE" || fail "uv and pip use different indexes"
grep -Fq 'https://registry.npmmirror.com' /etc/npmrc || fail "npm does not use npmmirror"
grep -Fq 'https://goproxy.cn,direct' /etc/environment || fail "Go proxy is not configured"
grep -Fq 'sparse+https://rsproxy.cn/index/' /home/user/.cargo/config.toml || fail "Cargo does not use RSProxy"
grep -Fq 'https://maven.aliyun.com/repository/public' /home/user/.m2/settings.xml || fail "Maven does not use Aliyun"
grep -Fq 'https://mirrors.cloud.tencent.com/rubygems/' /home/user/.gemrc || fail "RubyGems does not use Tencent Cloud"
grep -Fq 'https://mirrors.aliyun.com/composer/' /home/user/.config/composer/config.json || fail "Composer does not use Aliyun"
[[ ! -e /etc/apt/apt.conf.d/docker-clean ]] || fail "APT docker-clean defeats BuildKit package caching"
grep -Fq 'APT::Keep-Downloaded-Packages "true"' /etc/apt/apt.conf.d/keep-cache || fail "APT package caching is not enabled"

# 实际依赖解析验证：确认真实请求只到达配置的国内镜像。
assert_yarn_uses_npmmirror
assert_bun_uses_npmmirror
assert_bundler_uses_mirror

# ── 排除项 ────────────────────────────────────────────────────

assert_absent codex
assert_absent dockerd
assert_absent swift
assert_absent swiftly
assert_absent erl
assert_absent erlc
assert_absent elixir
assert_absent iex
assert_absent pyenv
assert_absent nvm
assert_absent rustup

[[ ! -S /var/run/docker.sock ]] || fail "Docker socket must not be present"

printf 'sandbox image runtime contract passed on %s\n' "$SANDBOX_PLATFORM"
