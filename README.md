# Sclip

原生 macOS 菜单栏工具，截图、录屏、翻译、剪贴板历史和文件中转大杂烩

需要 Apple Silicon 和 macOS 15 或更高版本。

![Sclip 截图：刘海中转站、划词翻译、CTS、截图编辑、剪贴板历史](Docs/screenshots.jpg)

## 功能特色

- **截图**：所有常规截图功能都有，设计参考了付费软件，具有长截图功能，拼接效果还不错
- **录屏**：支持GIF。
- **识别文字**：使用百度模型离线 OCR，质量比Apple系统效果更好。
- **翻译**：输入、划词或截图翻译，支持 Google、DeepL、Gemini、DeepSeek 和 OpenAI，前二者无需添加API，这得益于对Easydict项目的借鉴。
- **CTS**：你在安卓上熟悉的circle to search。
- **剪贴板历史**：可自动去掉链接里的跟踪参数，规则可编辑。
- **刘海中转站**：不支持灵动岛屏幕。

## 默认快捷键

| 功能 | 快捷键 |
| --- | --- |
| 区域截图 | ⇧⌘6 |
| 截图工作台 | ⇧⌘1 |
| 长截图 | ⇧⌘9 |
| 录屏 | ⇧⌘8 |
| 剪贴板历史 | ⇧⌘V |
| 输入 / 划词 / 截图翻译 | ⌥A / ⌥D / ⌥S |
| 识别文字并复制 | ⌥⇧S |

全部快捷键都可以在设置里查看和修改。

## 构建

需要 Xcode 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)，签名证书在 `project.yml` 中配置。

```sh
bash Scripts/build.sh
```

产物是 `build/Sclip.app`。想放到其他磁盘，用 `SCLIP_BUILD_DIR=/路径` 指定输出目录。

## 许可

GPL-3.0，第三方组件见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
