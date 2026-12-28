# Audio Edit

iOS 音频编辑 App：剪辑、人声降噪、人声/背景分离、淡入淡出。
原生 SwiftUI，最低 iOS 16，iPhone + iPad。所有处理都在本机完成，不上传音频。

## 功能

- 文件库：导入音频（文件选择器，或在其他 App 里「用 Audio Edit 打开」），
  列表显示名称/时长/格式/大小，可删除、重命名；文件存 Documents，
  在「文件」App 里可见。
- 编辑页：波形显示、拖动选区、试听选区、播放/暂停/跳转。
- 基础剪辑（采样级处理）：裁剪保留选区、删除选区、在播放头分割为两个文件、
  多文件合并、音量增益（dB）、淡入/淡出（时长可调，线性/等功率曲线）、撤销一步。
- 人声降噪：针对录音人声，强力引擎 DeepFilterNet3（iOS 16 模型）/ 轻量引擎 RNNoise 可选，强度滑杆，原声/降噪对比试听，进度与取消。
- 人声/背景分离：本地 Demucs（HTDemucs）人声模型，背景声 = 原曲 − 人声（该模型最低 iOS 18，iOS 16/17 上此功能不可用，其余功能正常）；
  两轨可分别试听、保存、导出，也可一起分享。
- 拼接：编辑页选另一个音频拼接到末尾，可选交叉淡化（0/0.5/1/2 秒）。
- 导出分享：WAV（无损）/ M4A（AAC）/ MP3（LAME 编码，128/192/320 kbps）系统分享菜单。
- 导入格式：MP3、M4A、AAC、WAV、AIFF、FLAC、ALAC，以及 MP4/MOV 的音轨。

## 构建

需要 XcodeGen 生成工程；模型与权重不进 git，构建前先下载校验：

```sh
bash Scripts/fetch-models.sh   # 下载 RNNoise 权重 + 分离模型，SHA256 校验
brew install xcodegen
xcodegen generate
open AudioEdit.xcodeproj
```

CI（GitHub Actions，macOS）自动跑单元测试、模拟器构建与截图、
打包未签名 IPA 并上传 artifact。未签名 IPA 需自行签名安装。

## 开源组件与许可证

- RNNoise（人声降噪）：xiph/rnnoise，BSD-3-Clause，见 `LICENSES/`。
- Demucs / HTDemucs（分离模型）：Meta，MIT License。
- HTDemucs 人声 CoreML 模型：tlfares/htdemucs-vocals-coreml，MIT License。
- StemDSP（STFT/iSTFT）：tsyrenov1987/demucs-coreml-ios，MIT License，
  源码在 `AudioEdit/Vendor/StemDSP/`。
- DeepFilterNet3（强力人声降噪）：MIT / Apache-2.0。

App 内「关于与开源许可」页有完整署名与许可证文本。
