# Friday 技术说明

[中文首页](../README.md) · [English](../README.en.md)

Friday.swift 在一个 NSApplication 中创建一个菜单栏图标。启动时建立面板监控和语音控制器，退出后释放本地麦克风。没有登录项注册逻辑。

- PanelReader 读取 Skydive 的辅助功能按钮。原有闲置提醒使用面板活动与键鼠状态，默认不自动结束任务。
- Wake 使用 AVAudioEngine 和只允许本机识别的 SFSpeechRecognizer。等待时优先英文，Skydive 监听时优先中文。识别流定期重建，计时使用系统运行时间。
- 识别结果变化会重置计时。300 秒后只尝试展开语音输入和静音，不按 Esc。声音可能被误识别，不能用作身份验证。
- 朗读通过 bin/friday-voice 按需调用 Python。可选 Kokoro 可能保留模型工作进程。无需另开菜单栏应用。
