# Clio 正式分发与升级验收

门禁/开关/默认关闭项：本地 `--debug` 不求发行资质。`--release` 需要指定的 Apple 团队、唯一有效的 Developer ID Application 签名身份（含配对私钥）和已配置的 notarytool 凭据配置名称。不会降级为开发签名。

## 发行入口

1. 在发行 Mac 上确认团队与上一正式版一致，按 Apple 的[公证说明](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)在本机配置凭据。不要把凭据、证书私钥或密码写入仓库或命令参数。更新 `scripts/bundle-app.sh` 内的版本及构建号，不复用旧标签。运行 `./scripts/run-tests.sh`。
2. **仅获准向 Apple 提交后**，在待发行提交上执行 `./scripts/bundle-app.sh --release TEAM_ID NOTARY_PROFILE`，两个占位符分别替换为 10 位团队 ID 和本机配置名称。该命令会联系时间戳服务、向 Apple 提交应用和 DMG，不会发布 GitHub Release。
3. 仅使用成功输出的 `build/release-X.Y.Z/`。先公证应用并装订，再生成更新器使用的 ZIP（不能给 ZIP 本身装订）；签名、公证并装订 DMG。脚本复核解压及挂载后的应用、票据、系统评估与 SHA-256。若公证、Gatekeeper 或 XProtect 诊断报错，停止分发，查看 Apple 公证日志及系统诊断，必要时向 Apple 反馈。
4. 另获发布批准后，只上传匹配 `vX.Y.Z` 的 `Clio-vX.Y.Z-macos-arm64.zip`、同名 DMG 和 `SHA256SUMS.txt`。不要重新打包。回下载核对摘要、架构、版本和签名。

## 放行验收

- 在干净的独立图形会话或测试 Mac 中，通过浏览器下载最终 DMG 和 ZIP，保留下载隔离。分别验证安装、首次启动、系统评估；不要在日常工作账户注册同标识副本。
- 用三个递增的同团队公证版本 A → B → C 验证。A 首次允许辅助功能；B、C 使用默认更新路径。每次检查应用启动、直贴无需重复授权、历史及登录项目标正确。另以其他团队签名的同名测试包验证拒绝，自动安装和手动打开均不得放行。
- 1.4.1 及更早版的自签名身份不等同于 Developer ID，首次迁移请手动安装可信版本并重新核实授权。后续保持 `com.clio.app`、相同团队和兼容的[指定要求](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)，不固定某一张叶证书。Gatekeeper 首次打开确认与辅助功能权限是两项独立检查，不能保证系统永不再询问。
