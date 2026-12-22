# Third-Party Notices & Credits

This repository is licensed under the **BSD 2-Clause License** (see [LICENSE](LICENSE)).
It incorporates or references normative AV1 tables, transform schedules, SDK headers,
and integration interfaces from the projects listed below.

---

## 1. Alliance for Open Media (AV1 Specification & Patents)

- **AV1 Bitstream & Decoding Process Specification**:
  <https://github.com/AOMediaCodec/av1-spec>
- **AOMedia Patent License 1.0**:
  AV1 is offered royalty-free by the Alliance for Open Media under the
  AOMedia Patent License 1.0 (<https://aomedia.org/license/patent-license/>).
  This project does not grant any independent patent licenses; see the AOMedia
  Patent License 1.0 for patent terms.

---

## 2. AviUtl ExEdit2 Plugin SDK (`integrations/aviutl2/output2.h`)

`integrations/aviutl2/output2.h` is redistributed (UTF-8 encoded) from the
official **AviUtl ExEdit2 Plugin SDK** under the MIT License.

```
MIT License

Copyright (c) 2025 Kenkun

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## 3. AV1 Normative Tables & Range Coding References (`av1gpu` / `libaom`)

The normative AV1 default CDFs and specification tables in
`tools/solo_tables.json` (used by `tools/solo_tables.py` and `tools/solo_v2_tables.py`)
were derived from the AV1 Bitstream Specification via `maddog107/av1gpu` and `libaom`.

### `maddog107/av1gpu` (BSD 2-Clause License)

```
Copyright (c) 2026, maddog107 and the av1gpu contributors

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

### `libaom` (BSD 2-Clause License)

```
Copyright (c) 2016, Alliance for Open Media. All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

---

## 4. SVT-AV1 Integer Transform Butterfly Schedules (`tools/solo_butterflies.glsl`)

The integer DCT/ADST butterfly schedules in `tools/solo_butterflies.glsl`
(generated by `tools/solo_v2_tables.py`) follow the AV1 integer transform
definitions in **SVT-AV1**.

```
BSD 3-Clause Clear License (The Clear BSD License)

Copyright (c) 2021, Alliance for Open Media
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted (subject to the limitations in the disclaimer below)
provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

3. Neither the name of the Alliance for Open Media nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

NO EXPRESS OR IMPLIED LICENSES TO ANY PARTY'S PATENT RIGHTS ARE GRANTED BY THIS LICENSE.
THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY
EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES
OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL
THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT
OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

```
BSD 2-Clause License

Copyright (c) 2019, Alliance for Open Media. All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS
FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE
COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT,
INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING,
BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT
LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN
ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.
```

---

## 5. Host Application Integrations (External Dependencies)

None of the source code of OBS Studio, FFmpeg, or Vulkan SDK is redistributed in
this repository; only integration adapters are included.

- **OBS Studio** (`integrations/obs/solo_obs.cpp`):
  - The adapter source is licensed under BSD 2-Clause.
  - Because `libobs` is licensed under **GPLv2 or later**, compiled plugin
    binaries (`anygpuav1_solo.dll` / `libanygpuav1_solo.so`) linked against
    OBS Studio must be distributed under the terms of **GPLv2 or later**.
- **FFmpeg** (`integrations/ffmpeg/anygpu_solo_enc.c`):
  - The adapter source is licensed under BSD 2-Clause (compatible with both
    LGPLv2.1+ and GPLv2+). Compiled `ffmpeg` binaries follow the FFmpeg build
    configuration's license.
- **Vulkan API / glslc / spirv-tools**:
  - Khronos Vulkan API headers/loader (Apache-2.0 / MIT).

---

## 6. Research & Architectural References

The design of GPU-side frame-level batching, GPU-MCU indirect execution, and
Vulkan Compute AV1 encoding drew inspiration from and was informed by the
following open-source projects and technical writings (no proprietary or
incompatible code was copied):

- [AOMediaCodec/SVT-AV1](https://gitlab.com/AOMediaCodec/SVT-AV1) — AV1 reference architecture & benchmark baseline
- [maddog107/av1gpu](https://github.com/maddog107/av1gpu) — GPU AV1 syntax & table generation reference
- [7drien/av1forGPU](https://github.com/7drien/av1forGPU) — Frame-batched GPU block analysis ideas
- [kusuriya-labs/shelf](https://github.com/kusuriya-labs/shelf) — GPU-MCU / workgroup scheduling insights
- [jyohukuchan/rdna2-av1-gpu-encoding-postmortem](https://github.com/jyohukuchan/rdna2-av1-gpu-encoding-postmortem) — Postmortem on GPU synchronization bottlenecks in AV1 encoding
- [DeadFrostt/MetalAV1](https://github.com/DeadFrostt/MetalAV1) — GPU motion estimation reference
- [Netflix/vmaf](https://github.com/Netflix/vmaf) & [videolan/dav1d](https://code.videolan.org/videolan/dav1d) — Quality & conformance verification tools
