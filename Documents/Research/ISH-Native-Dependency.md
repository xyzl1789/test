# iSH 原生依赖

## 来源固定

测试版的 iSH 原生依赖来自 OpenMinis 的公开仓库：

- OpenMinis：`https://github.com/OpenMinis/OpenMinis`
- 固定提交：`91901db77349579890c2449d607a19e93caf5274`
- 根许可证：GPLv3，文件为 `LICENSE`
- 第三方清单：`THIRD_PARTY_LICENSES.md`
- 构建入口：`deps/build_ish.sh release`
- AOT 入口：`deps/build_aot.sh`，由 `build_ish.sh` 自动调用
- iSH 子模块：`https://github.com/OpenMinis/ish-arm64`
- `.gitmodules` 声明的分支：`master`
- 子模块固定提交：`8a61cd5d3a6e226d6a56cfd556123b8658225f69`

固定 iSH 提交的许可证材料为：

- `LICENSE.md`：iSH 主体 GPLv3；`0e3a4144f93135c4fd618c8397d2cfd87194f69f` 之后的贡献另有 GPLv2 许可声明。
- `LICENSE.IOS`：针对 Apple App Store 条款冲突的额外不追诉承诺；它没有取消 GPL 的源码和许可证文本义务。
- `deps/.gitmodules`：递归依赖为 `deps/libapps`、`deps/libarchive`、`deps/linux`。
- 固定 nested gitlink：`libapps` = `b8cacae35e5b11d64bb736a053921c16ca7faf9e`，`libarchive` = `fc6563f5130d8a7ee1fc27c0e55baef35119f26c`，`linux` = `8ec9bf17f89c6dba818f3ed2427de4223e78644a`。

专用工作流在 macOS runner 上按上述提交初始化所有递归子模块，构建 iOS device `arm64` 静态库、头文件、VDSO 和 AOT 静态库，并检查每个 `.a` 文件确实包含 `arm64`。artifact 同时保存 OpenMinis 根许可证、第三方清单、iSH 的 `LICENSE.md`、`LICENSE.IOS`、nested submodule 状态、递归扫描到的 `LICENSE*`/`COPYING*`/`NOTICE*` 文件及其路径清单。

## 许可证与源码获取

test 仓库自身继续使用根目录的 MIT License。OpenMinis/iSH 依赖按各自上游许可证提供，不能用 test 的 MIT 声明覆盖它们。OpenMinis 的第三方清单指出 iSH 是 GPL-3.0，后续贡献还涉及 GPL-2.0；Alpine rootfs 是构建时下载的包许可证聚合物，不能把 rootfs 的许可证假定为单一 MIT 或 GPL 文件。

artifact 中的许可证和来源说明不能替代 GPLv3/GPLv2 对应源码。对应源码通过固定公开仓库和提交获取，工作流将这些固定来源写入 `SOURCE-COMMIT.txt`；使用或分发链接后的 iSH 代码时，必须同时提供对应源码、许可证文本和上游第三方材料。`LICENSE.IOS` 的 App Store 例外只处理其明示的条款冲突，不放宽这些义务。

本次 `Licenses/review.json` 增加的是独立的 `nativeDependencyReviews` 审查记录，供 native dependency artifact 使用，不把尚未链接进 App 的 iSH 错误地加入 `Licenses.json` 的应用依赖清单。只有真正链接进 App/worker 后，才应按 `Licenses/README.md` 的组件目录、完整许可证文本和 `gplExceptions` 规则重新审查。

## 当前边界

这一步只准备后续集成所需的 native dependency。test 当前没有把 `deps/libs`、`deps/include` 或 `deps/resources` 接入 iSH 运行时目标，因此成功生成 artifact 不代表 iSH 已经接入应用；后续仍需单独完成链接、资源复制、rootfs 设置项首次下载和运行时初始化。正式版没有修改。
