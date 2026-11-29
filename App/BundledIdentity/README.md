# 配件身份（MFi identity）

`certificate.p7b`、`leaf.cer`、`private.x963` 三件套来自 Apple MFi 配件认证身份，**不能提交到公开仓库**（`.gitignore` 已按扩展名拦截）。

## 构建时注入

GitHub Actions 从仓库 Secrets 读取，构建前写入本目录，`Tools/generate_project.py` 会把它们复制到 App 包根目录，`AccessoryIdentityStore.bundled()` 在运行时加载：

| Secret | 内容 |
| --- | --- |
| `MFI_CERT_P7B_B64` | `certificate.p7b` 的 base64 |
| `MFI_LEAF_CER_B64` | `leaf.cer` 的 base64 |
| `MFI_PRIVATE_X963_B64` | `private.x963` 的 base64 |

没有配置时流水线仍能编译，产物不含身份，本机 CarPlay 会话无法建立（日志会提示身份缺失）。

## 本地构建

把三个文件放进本目录，然后：

```sh
python3 Tools/generate_project.py
xcodebuild -project TDSCarKit.xcodeproj -scheme TDSCarKit \
  -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO
```
