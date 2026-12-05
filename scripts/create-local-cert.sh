#!/bin/bash
set -euo pipefail

if security find-identity -p codesigning 2>/dev/null | grep -q '"LanDesk Local Dev"'; then
  echo "✅ 检测到本地代码签名证书 \"LanDesk Local Dev\"，后续在项目目录运行 bash scripts/build.sh 将自动使用该证书签名，覆盖升级无需重勾系统权限。"
  exit 0
fi

cat << 'EOF'
尚未检测到 "LanDesk Local Dev" 本地自签名证书。

无付费 Apple 开发者账号时，只需 20 秒在 macOS 自带「钥匙串访问」创建一张永久代码签名证书，即可在以后重新编译升级时保留「屏幕录制 / 辅助功能」权限，不必每次重勾：

1. 打开「钥匙串访问」(Keychain Access.app)
2. 顶部菜单栏点击：钥匙串访问 → 证书助理 → 创建证书...
3. 名称填写：LanDesk Local Dev
4. 身份类型：自签名根证书
5. 证书类型：代码签名
6. 点击「创建」即可，无需修改其它默认选项。

创建完成后，再次运行：
  cd /Users/xxqq/.gemini/antigravity/scratch/LanDesk && bash scripts/build.sh
脚本会自动识别并用该证书签名。
EOF
