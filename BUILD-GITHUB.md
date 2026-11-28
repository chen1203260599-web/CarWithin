# 用 GitHub Actions 打包（iOS 16 / 未签名）

本仓库是 [xmz28/CarWithin](https://github.com/xmz28/CarWithin) 的构建用 fork。源码、许可证（AGPL-3.0）与全部第三方声明均来自上游，本 fork 只额外增加了一条 GitHub Actions 流水线，用于在 macOS 上产出**未签名 IPA**。

## 工作流做了什么

`.github/workflows/build-ios16.yml`：

1. 在 `macos-15` 运行器上选择可用的 Xcode 16.x；
2. 运行 `python3 Tools/generate_project.py` 生成 `TDSCarKit.xcodeproj`；
3. `xcodebuild -configuration Release -sdk iphoneos`，显式指定 `IPHONEOS_DEPLOYMENT_TARGET=16.0`，并关闭全部签名（`CODE_SIGNING_ALLOWED=NO`）；
4. 校验产物：`lipo -info` 必须为 arm64，`Info.plist` 的 `MinimumOSVersion` 必须为 16.0；
5. 打成 `Payload/` 结构并 zip 成 `CarWithin-<版本>-<构建号>-ios16-unsigned.ipa`，附 SHA256；
6. 以 artifact 形式保存 90 天；如果是打 tag 或发布 Release，则自动上传到 Release 附件。

## 怎么用

- **自动**：推送到 `main`、发起 PR、或手动 `Run workflow`，都会产出 IPA。
- **打版本**：`git tag v1.0.6 && git push origin v1.0.6`，构建完成后 IPA 自动挂到 Release 上。
- **下载**：仓库 Actions → 对应的 run → Artifacts → `CarWithin-unsigned-ios16`。

## 安装

未签名 IPA 需要自行签名后安装（Sideloadly / AltStore / TrollStore 等），首次运行需在 iOS 设置里信任描述文件或开启开发者模式。最低 iOS 16.0，仅 arm64。

## 重要限制

- 本仓库**不包含** Apple MFi 配件身份文件（`certificate.p7b`、`leaf.cer`、`private.x963`）。没有这些文件仍可编译、可安装，但**本机 CarPlay 会话无法真正建立**；需要时自行按 `SOURCE-BUILD.md` 放入 `App/BundledIdentity/`，且不要提交到公开仓库。
- 应用使用 CarPlay / MFi 私有接口，只能侧载，系统升级后可能失效。
- 上游是 AGPL-3.0：分发本仓库构建的 IPA 时，请一并提供对应源码（即本仓库）与 `LICENSES/`、`THIRD_PARTY_NOTICES.txt`。
