# 用小米 MiMo 朗读中文

[返回中文首页](README.md) · [English](docs/MIMO.md)

MiMo 将**待朗读的文字**发送到小米云端，返回音频后由 Mac 播放。默认使用 MiMo-V2.5-TTS、音色「苏打」、WAV 格式。使用前查看自己账号的服务权限与计费。仅使用 Sky Dive 唤醒功能不需要开通 MiMo。

### 1. 保管密钥

在 Mac「钥匙串访问」中新建密码项目，项目名称填 `friday-mimo`，账户填 `api-key`，密码栏填你自己的密钥。不要将密钥写进 README、源码、TOML、截图或终端命令。程序还支持环境变量 MIMO_API_KEY 和受限本地文件，查找顺序见[详细说明](docs/MIMO.md)。

### 2. 选择中文后端

在项目根目录执行以下命令。已存在的配置不会被覆盖。

```bash
cp -n friday-voice.example.toml friday-voice.toml
```

用文本编辑器修改原有段落中的对应项，保留其他设置，不要重复创建同名段落。

```toml
[voice]
backend = "mimo"

[hook]
allow_cloud = false
```

### 3. 先试听一句

下面的命令会实际向小米发起一次请求，可能产生费用。

```bash
bin/friday-voice say --cloud "你好，这是中文语音测试。"
```

如果只想手动试音，保留 false。如果要让 Friday 或 hook 以云语音朗读回复，确认内容适合发送后，将上述 allow_cloud 改为 true。随时改回 false 即可关闭该路径的云朗读。

### 4. 没有声音时

检查脚本执行权限、配置所在目录、钥匙串项目名和账户名，再检查服务额度及网络。没有密钥或未授权时会报错。不要把密钥贴到公开 Issue。离线模拟测试不会验证实际音色或计费。

旧版迁移时，如果 Friday 专用密钥文件不存在，会尝试读取同一用户原有的受限 Jarvis 密钥文件。无需将它复制到项目中。
