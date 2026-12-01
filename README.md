# Codex T3 Sync

Codex T3 Sync 是 macOS 上的本地会话同步工具。它配对 Codex 和 T3 Code 的对话，自动写入新增消息与支持的截图，也能在另一端登记新增的本地项目。

- Codex 对话可在 T3 查看。T3 的 Codex 提供方沿用原生 Codex 会话；Antigravity 等提供方的对话会写入一条可在 Codex 中读取的配对会话，后续消息继续写入同一条。
- Codex 持有配对会话的写入锁时，来自 T3 的新增消息会排队，锁释放后自动补写。
- 项目按实际本地目录对齐。两端已登记同一目录时复用现有项目。首次读取目录清单时建立基线，此后新增的项目可在另一端登记到同一目录。项目文件由两端直接读取。
- 面板可暂停同步、开关新增项目对齐，并查看写入与截图状态。在「同步设置」→「同步选项」→「应用」中可独立开关程序坞和菜单栏图标。
- 已配对会话只在一端存在时，面板会列入「待核对」。可以逐条确认回补，沿用原配对、会话 ID 和现存会话的归档状态。
- 在一端删除已配对的对话，另一端也会删除。暂停同步或 T3 对话正在执行时，删除会等待。删除确认后，同步器会清理 Codex 本机侧栏的对应索引。已打开的 Codex 窗口会在重新读取列表时更新显示。删除 Codex 会话前，会把这次删除对应的文件备份到 `~/Library/Application Support/Codex T3 Sync/deleted-codex-conversations`，保留 30 天。将备份放回 Codex 的会话目录后，同步器会恢复原 T3 对话，旧版的备份也适用。恢复时读不到的截图（文件已删除、图片损坏或过大）会跳过，不会挡住恢复，也不会列入「待核对」；暂时读取失败的截图会先自动重试几次。从 T3 回补到 Codex 时，找不到的截图会以文件名写在消息里。Codex 目录里一条会话都读不到时，配对会话会列入「待核对」。归档和项目移除由各应用自行管理。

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

1. 在 T3 桌面端的环境设置中关闭「本地环境」，让桌面端完成重启。
2. 打开同步器，选择「自动检测」或「手动指定」，点「测试连接」，再点「保存并应用」。保持 T3 桌面端打开，待同步后台进入运行状态。
3. 在终端运行 `t3 pair --base-dir ~/.t3`，打开输出中的 `App link`，在 T3 桌面端完成一次本机连接。以后重开 T3 会自动连接已保存的后台。

同步器在 T3 桌面端打开时通过 `127.0.0.1:3773` 提供本机连接，并随桌面端状态切换运行模式。从旧版升级时，用新构建的应用替换旧版，打开后点「更新同步组件」。已有连接配置和对话配对可继续使用。T3 新项目文件夹与项目对齐开关在「同步设置」的「同步选项」中。

可为当前设置的 T3 新项目目录启用自动信任。启用后，T3 通过「新建项目」实际创建的一级子目录会在登记前写入 Codex 的信任设置。已有项目、添加已有文件夹、其他目录和明确设为不信任的路径沿用原有设置。

点窗口的 X 会关闭面板，后台继续同步。通过程序坞或应用菜单选择「退出」会先停止同步后台。再次打开同步器会启动已配置的后台。

## 查验

应用安装到用户的 `~/Applications` 后，可以用下面的命令检查状态。应用目录生效后，再用 `--verify-engine` 校验已准备的同步组件。

```sh
"$HOME/Applications/Codex T3 Sync.app/Contents/MacOS/Codex T3 Sync" --status
"$HOME/Applications/Codex T3 Sync.app/Contents/MacOS/Codex T3 Sync" --verify-engine
```

面板里的「查看日志」打开 `~/Library/Application Support/Codex T3 Sync/server-startup.log`。写入即将达到 256 MiB 时，后台会先轮转日志，保留约 32 MiB 的近期记录，然后继续写入。

## 许可

本项目采用 [MIT 许可证](LICENSE)。补丁面向 [T3 Code](https://github.com/pingdotgg/t3code)，许可证保留了上游版权声明。
