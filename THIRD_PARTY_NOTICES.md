# Third-party notices

Sclip is distributed under the GNU General Public License, version 3 (GPL-3.0-only). See [LICENSE](LICENSE).
It contains, or is derived from, the works below. Their licenses are compatible with GPL-3.0 and stay in force for
those parts.

| Component | License | How it is used |
| --- | --- | --- |
| Easydict | GPL-3.0 | Code and assets, ported and modified |
| ONNX Runtime 1.32.0 | MIT | Unmodified binary library |
| PP-OCRv5 models, PaddleOCR / PaddleX | Apache-2.0 | Converted models, ported code |

## Easydict

- Source: https://github.com/tisfeng/Easydict, revision `8c120ff57ac141bc91006177f449cc8e48592893`
- Copyright © 2023–2026 izual and Easydict contributors. License: GPL-3.0 ([LICENSE](LICENSE)).
- Because Sclip contains code derived from Easydict, Sclip as a whole is licensed under GPL-3.0.
- Changes: rewritten in Swift for Sclip in 2026. Derived parts are the Google and DeepL request and response handling, the
  selection reading with its copy fallback, and the behavior, dimensions, layout and colors of the translation popup
  (from `EZMiniQueryWindow`, `EZBaseQueryWindow`, `EZTitlebar`, `EZQueryView`, `EZSelectLanguageCell`, `EZResultView`).
- The icons in `Sclip/Resources/Services.xcassets` are copied from Easydict.
- Easydict names Bob (GPL-3.0) as the foundation of its original implementation.

## ONNX Runtime

- Source: https://github.com/microsoft/onnxruntime/tree/v1.32.0
- Copyright © Microsoft Corporation. License: MIT.
- `libonnxruntime.1.dylib` is the official macOS arm64 build from the Microsoft.ML.OnnxRuntime NuGet package.
- License text and the notices of its own dependencies: `Vendor/onnxruntime/LICENSE` and
  `Vendor/onnxruntime/ThirdPartyNotices.txt`.

## PaddleOCR

- Source: https://github.com/PaddlePaddle/PaddleOCR and https://github.com/PaddlePaddle/PaddleX
- Copyright © PaddlePaddle Authors. License: Apache-2.0 ([Licenses/Apache-2.0.txt](Licenses/Apache-2.0.txt)).
- Files: `Sclip/Resources/OCR/ppocrv5_det.onnx`, `ppocrv5_rec.onnx` and `ppocrv5_dict.txt`.
- Changes: the PP-OCRv5 mobile models were converted from the PaddlePaddle format to ONNX with paddle2onnx, and their
  HardSwish and HardSigmoid nodes were expanded into equivalent Mul, Add and Clip nodes.
- `Sclip/OCR/PPOCR.swift` is a Swift port of the detection and recognition pre- and post-processing.

## In the app

The app contains this file, `LICENSE`, and the license texts above in `Contents/Resources`
(`Apache-2.0.txt`, `ONNXRuntime-LICENSE.txt`, `ONNXRuntime-ThirdPartyNotices.txt`).

## Trademarks

Google, DeepL, Gemini, DeepSeek, OpenAI and other names and logos belong to their owners. They only identify the
services a user can choose. Sclip is not affiliated with or endorsed by them.
