# Friday for Skydive · 语音唤醒与中文朗读

**简体中文** · [English](README.en.md)　｜　[小米 MiMo 中文语音配置](MIMO.zh-CN.md) · [测试清单](TESTING.md)

**一个 Mac 菜单栏应用，集成语音唤醒、中文朗读和闲置静音。** 使用 Skydive 时手动打开 Friday。说「Sky Dive」唤醒，说「休息一下」静音。没有识别到新语音约 5 分钟后，Friday 会尝试关闭 Skydive 的麦克风，保留当前任务。

> **测试版** · 语音指令与计时逻辑已通过离线测试，真实唤醒和静音仍待实机验证。请以 Skydive 的麦克风状态为准。本项目不会增加 Skydive 使用额度。

## 它是怎么工作的？

| 你做什么 | Friday 做什么 |
| --- | --- |
| 打开 Friday | 只出现一个菜单栏图标。所有语音控制都在同一个菜单里，不注册开机启动 |
| 说「Sky Dive」 | 用 Mac 本机语音识别检测唤醒词，查找 Skydive 面板并尝试打开语音输入 |
| 说出任务 | 由 Skydive 操作电脑。Friday 根据新识别到的话语重新计算 5 分钟 |
| 想听中文回复 | 按 Control + Option + J，输入文字并回车朗读。也可通过[自定义指令](skydive/custom-instructions.md)让 Skydive 把回复交给 Friday |
| 说「休息一下」或约 5 分钟没有新语音 | 尝试点击 Skydive 的静音按钮。这条路径不发送 Esc，也不结束任务 |
| 不再需要唤醒 | 点「暂停本地麦克风」或「退出 Friday」。再次使用时手动开启 |

**静音和退出有区别。** Skydive 静音后，Friday 仍会在本机等待下一次唤醒。暂停 Friday 也不会替你关闭 Skydive。要完全停止监听，请先确认 Skydive 已静音，再暂停或退出 Friday。

## 从零开始

需要 Apple 芯片 Mac、macOS 14.2 或更新版本、支持 Skydive 的 ChatGPT 桌面版、Xcode 命令行工具。开发验证环境为 macOS 26。朗读引擎需要 Python 3.14，语音唤醒不需要 MiMo 密钥。请先确认 Skydive 本身能使用。

**1. 下载与安装**　点击 GitHub 的绿色 Code 按钮，选择 Download ZIP，解压到长期保留的位置。在终端进入项目根目录，执行以下命令。

```bash
chmod +x bin/friday-voice friday/build.sh friday/probe/build.sh friday/trials/esc-trials.sh
bash friday/build.sh --install
open ~/Applications/Friday.app
```

只需安装 Friday.app。安装后请保留源码文件夹，应用会调用其中的朗读脚本。升级前退出 Friday，把旧版应用移到备份位置，再重新构建。如果你之前使用 Jarvis，请先退出旧版及其唤醒组件，避免快捷键冲突。

**2. 授权**　打开「系统设置 → 隐私与安全性」，按提示给 Friday 授予辅助功能、麦克风和语音识别权限。点击 Friday 菜单的「检查权限并重试」。请确认系统有可用的中英文离线语音识别资源。

**3. 手动使用**　先打开 ChatGPT。之后可以自己启动 Friday，也可以让 Skydive 执行「打开我的应用程序文件夹里的 Friday」。只有 Friday 已经运行且本地麦克风未暂停时，唤醒词才有效。退出后不会在下次开机自动运行。

## 中文朗读与隐私

- **小米 MiMo**　[中文设置教程](MIMO.zh-CN.md)包含密钥保管、后端选择、默认音色「苏打」和试音步骤。开启后待朗读的文字会发给小米，可能产生费用。项目不附带任何用户密钥。
- **本地朗读**　可用 macOS 系统语音或选装 Kokoro 英文语音。按 Control + Option + 句号停止播放。停止播放不会关闭麦克风。
- **语音唤醒**　只用苹果本机识别，离线识别不可用时不回退到云端。Friday 不把唤醒录音或转写写入文件。附近的人声、外放和识别误差都可能影响唤醒和计时。Skydive 的数据处理与用量见 [OpenAI 使用说明](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows)。

## 常见问题

**说了唤醒词没反应？** 查看 Friday 菜单里的权限和识别状态，试用「唤醒 Skydive」。找不到面板时程序会尝试默认快捷键 Control + Space，请检查是否与输入法冲突。Skydive 界面文字、版本变化和额度不足也可能使唤醒失败。

**为什么还会出现闲置提醒？** 这是单独的面板监控功能。只想静音时，保持「Auto-Stop When I'm Away」关闭（默认关闭）。主动开启这个选项后，长期离开键鼠时可能停止整个任务。

**如何判断是否成功？** 开启后看 Skydive 是否显示监听。静音后检查麦克风图标。如果没有确认静音，请手动点麦克风。不要仅凭窗口缩小判断。

## 项目来源与许可

由 [zqq3999](https://github.com/zqq3999) 维护。Friday 基于原作者 **plazatm** 的 [Jarvis for Skydive](https://github.com/plazatm/skydive-jarvis-voice) 开发，加入中文 MiMo 适配、语音唤醒、定时静音和统一菜单。保留原作者版权声明与 [MIT 许可全文](LICENSE)。本项目与 OpenAI、小米无官方隶属关系。

## 一起改进 Friday

欢迎 [Fork 并提交 Pull Request](CONTRIBUTING.md)，也可以[反馈问题](https://github.com/zqq3999/skydive-friday-voice-zh/issues)。
