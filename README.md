# Codex T3 Sync

Codex T3 Sync 是 macOS 上的本地会话同步工具。它将 Codex 和 T3 Code 的会话配对，支持同步消息、截图、归档状态和项目。面板可查看同步状态、处理待确认的截图，并分别设置各个同步方向。

## 环境要求

- Apple 芯片 Mac，macOS 13 或更新版本
- [T3 Code 0.1.13 的官方 Apple Silicon 安装包](https://github.com/pingdotgg/t3code/releases/tag/v0.1.13)，应用路径为 `/Applications/T3 Code (Beta).app`
- 已在本机初始化的 Codex 会话目录，通常为 `~/.codex`
- Python 3.9 或更新版本，以及能通过 `xcrun` 调用 Swift 和 Clang 的 Xcode 工具链

## 构建与安装

```sh
git clone https://github.com/zhangzhangluzi/codex-t3-sync.git
cd codex-t3-sync
python3 build.py
```

把构建产物 `build/Codex T3 Sync.app` 放入「应用程序」或用户的 `~/Applications`，然后打开。构建脚本会根据已安装的 T3 Code 准备匹配的同步组件，并对本机构建进行临时签名。要在本机生成拖拽安装镜像，可运行 `python3 build.py --dmg`。

首次打开同步器时，选择「自动检测」或「手动指定」，点「测试连接」，再点「保存并应用」。配置完成后可打开 T3 Code。同步器会检测 T3 Code 是否打开，并自动切换后台的运行模式。T3 Code 打开时，同步后台在本机监听 `127.0.0.1:3773`。在面板中可以按需启用永久删除同步。

## 查验

应用安装到用户的 `~/Applications` 后，可以用下面的命令检查状态。应用目录生效后，再用 `--verify-engine` 校验已准备的同步组件。

```sh
"$HOME/Applications/Codex T3 Sync.app/Contents/MacOS/Codex T3 Sync" --status
"$HOME/Applications/Codex T3 Sync.app/Contents/MacOS/Codex T3 Sync" --verify-engine
```

## 许可

本项目采用 [MIT 许可证](LICENSE)。补丁面向 [T3 Code](https://github.com/pingdotgg/t3code)，许可证保留了上游版权声明。
