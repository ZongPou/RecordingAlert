# RecordingAlert（Steam 音效扩展）

这是基于 hallowedthings/RecordingAlert 的 Windows OBS Lua 脚本，为开始、停止、暂停、恢复录制和添加章节标记提供不同的提示音。Beep 文件夹内置 Steam 原生音效：开始、停止和高光标记音，以及用于暂停和恢复的开关关闭、开启音。

## 环境

Windows 和 OBS Studio；此版本在 OBS Studio 33 / LuaJIT 下使用。脚本不注册热键，也不更改 OBS 输出设置。

## 安装

在仓库页面选择 Code → Download ZIP，解压到稳定的位置。保持 recording_alert.lua 和 Beep 文件夹在同一目录，保留 Beep 中五个 WAV 文件的名称。

打开 OBS，选择“工具 → 脚本”，点击“+”，选择解压后的 recording_alert.lua。脚本出现后即可使用；移动文件后需要重新加载脚本。

在 OBS“设置 → 快捷键”中自行设置开始、停止、暂停、恢复录制及添加章节标记的快捷键。脚本不会自动设置或覆盖这些快捷键。

## 使用

使用 OBS 的录制按钮或已设置的快捷键操作录制，脚本会随状态变化播放对应音效。添加章节标记需使用 OBS 支持章节的录制格式；录制中成功添加标记后会播放提示音，可能有短暂延迟。

在 OBS 的脚本窗口选中 recording_alert.lua，可使用测试按钮试听各提示音。提示音使用 Windows 播放设备；是否进入录制文件取决于 OBS 的音频采集和路由设置。

## 故障排查

没有声音：检查 Lua 文件与 Beep 是否相邻、五个 WAV 文件是否完整，再用脚本测试按钮试听并检查 Windows 输出设备和音量。还可查看 OBS 脚本日志。

章节没有提示：确认正在录制、所选格式支持章节，且 OBS 已成功添加章节标记。暂停或停止期间不会播放章节提示。

## 来源

上游项目：https://github.com/hallowedthings/RecordingAlert 。脚本许可证见仓库中的 LICENSE。Steam 音效来自 Steam 客户端；Steam 是 Valve 的商标。
