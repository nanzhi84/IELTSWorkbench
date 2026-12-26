# IELTS Workbench UI 设计系统规范

本文档定义 `IELTS Workbench` 原生 macOS 客户端的视觉风格、排版体系、色彩语义、对齐网格与组件约定。全部令牌与数值与 `app/Sources/Views/DesignSystem/` 现行实现一一对应，并由 `tests/test_design_system_lint.py` 作为静态门禁长期校验。

## 1. 视觉风格与核心原则

### 1.1 克制优先的原生 macOS 美学

1. **90/10 中性基底与单一强调色**：界面主体采用高对比中性灰与纯平画布，全应用仅保留一种强调色（Apple 蓝 `accent`），不使用红绿黄橙等多色相色板区分业务状态。
2. **平涂分层，避免框中套框**：内嵌内容区通过留白、字重与明度差建立层级，不叠多层卡片阴影或装饰性彩色竖条。仅浮层组件（菜单、划词气泡、Toast）使用 `floatingSurface` 的单层阴影与 `1px` 细描边。
3. **语义靠图标、字重、明度与线型传达**：正确与错误、已达标与待提升、证据句与已收藏词句通过统一的图标、删除线、点/虚/实下划线和对比度表达，避免高饱和色块干扰阅读。
4. **按意图显示次要控件（Intent Reveal）**：高频长列表与工具栏中的次要操作在静息态隐藏（保持占位不跳动），当指针靠近、悬停、选中或滚动停稳于阅读焦点行时淡入，维持阅读主视区的安静度。

### 1.2 四页结构约束与窗口基线

- **主窗口规格**：最小尺寸 `1024 × 680pt`（`MainWindowView`），顶部延展至窗口安全区，由固定宽 `200pt` 左侧栏与自适应主画布组成。
- **固定四页导航与底部设置**：侧栏顶部严格限定 `总览`、`刷题`、`复盘`、`词句` 四个主页面，底部固定提供 `设置` 入口；`复盘` 内置 `听力 / 阅读 / 写作 / 口语` 四分段（`口语` 只读），页面内部不再叠加二级导航栏。
- **单向视图分层**：`app/Sources/Views/` 严格遵循 `DesignSystem <- Shared <- Review/Components <- Feature Views` 单向依赖；`DesignSystem/` 持有全部令牌与基础原语，功能视图禁止跨目录横向引用。

---

## 2. 字号与排版体系

### 2.1 字体家族与中英混排

所有 SwiftUI 与 AppKit 文本（含 `SourceTextSurface`、作文/口语 `NSTextView` 与右键 `NSMenu` 的 `attributedTitle`）统一使用内置 `Geist` 字体，中文字符通过字体级联（cascade list）由系统 `PingFang SC` 接管（定义于 `GeistFonts.swift`）：

- **应用界面静态字体**：打包 4 个字重文件（`Geist-Regular.ttf`、`Geist-Medium.ttf`、`Geist-SemiBold.ttf`、`Geist-Bold.ttf`），进程启动时通过 `CTFontManagerRegisterFontURLs` 注册。
  - `Geist-Regular` 级联 `PingFangSC-Regular`
  - `Geist-Medium` 级联 `PingFangSC-Medium`
  - `Geist-SemiBold` 与 `Geist-Bold` 级联 `PingFangSC-Semibold`
- **刷题网页注入字体**：`KoolearnPurifier` 在纯净模式下向受支持页面注入单个可变字体 `Geist[wght].ttf`，全程零外部网络请求。

### 2.2 固定字号梯度与行高（`DS.Font`）

全应用仅允许以下 6 组排版角色，禁止引入额外字号、斜体（`.italic()`）、等宽字体族（`.monospaced()`）、字距调整、全大写装饰或 `.rounded` 设计变体：

| Token | 字号 / 字重 | 行高与行距 | 等宽数字变体 | 典型用途 |
|---|---|---|---|---|
| `focal` | `18pt` / Bold (`700`) | `lh28 = 28pt` | `focalTabular` | 核心焦点数值（总览总分、作文与口语总分）、词句详情主词头、冲刺单词题面 |
| `title` | `18pt` / SemiBold (`600`) | `lh28 = 28pt`（`lineSpacingTitle = 4`） | `titleTabular` / `nsTitle` | 页面分区标题、窗格标题、题组标题（如 `Questions 1–10`）、四科指标数值 |
| `reading` | `16pt` / Regular (`400`) | `lh28 = 28pt`（`lineSpacingReading = 8`） | `nsReading` | 阅读原文、听力脚本、作文原稿与范文、口语转译与示范正文、词句完整原句、冲刺多词/释义线索 |
| `readingStrong` | `16pt` / Medium (`500`) | `lh28 = 28pt` | `nsReadingStrong` | 原文或长文本内的行内强调片段 |
| `body` | `14pt` / Regular (`400`) | 单行 `lh20 = 20pt`；多行 `lh24 = 24pt`（`lineSpacingBodyMultiline = 4`） | `bodyTabular` / `nsBody(tabular:)` | 常规界面文案、菜单项、列表预览、错因诊断正文、图表坐标轴与次要说明 |
| `bodyStrong` | `14pt` / Medium (`500`) | `lh20 = 20pt` | `bodyStrongTabular` / `nsBodyStrong(tabular:)` | 选中标签、按钮文字、题号列（`Q1`–`Q40`）、选项字母、嵌入式诊断首句小标题 |

### 2.3 等宽数字（Tabular Figures）规范

分数、题号、时间轴（`00:00 / 05:57`）、百分比、菜单尾部计数与倒计时天数必须使用带等宽数字特性的令牌（SwiftUI 侧启用 `.monospacedDigit()`，AppKit 侧启用 `kNumberSpacingType` / `kMonospacedNumbersSelector`），确保列表纵列对齐且播放读数刷新时不抖动。

---

## 3. 色彩与语义 Token

### 3.1 明暗外观色板（`DS.Color`）

所有界面颜色由 `Theme.swift` 统一导出，支持 macOS 浅色与深色模式自适应（`NSColor` 动态外观匹配）。除 `DesignSystem/` 外禁止直接构造系统多色相（`systemRed` / `systemGreen` / `systemOrange` 等）、`.tertiary` 或裸 RGB/黑白值。

| Token | 浅色模式 | 深色模式 | 职责与边界 |
|---|---|---|---|
| `ink` / `nsInk` | `#181818` | `#F5F5F7` | 主标题、正文、激活图标、未达标单项分 |
| `inkSecondary` / `nsInkSecondary` | `#6A6A6A` | `#A1A1A6` | 次要说明、空闲图标、坐标轴、已达标单项分、正确作答 |
| `canvas` / `nsCanvas` | `#FFFFFF` | `#161617` | 全部内容工作区纯平画布、浮层底色 |
| `surface` | `#F5F5F7` | `#1D1D1F` | 侧栏底色、写作/口语句级展开块、预览画布底面（平涂，不用毛玻璃材质） |
| `fillHover` / `nsFillHover` | `#181818 @ 4%` | `#FFFFFF @ 6%` | 按钮/行悬停底、输入框静息底、错因芯片静息底、客观题选中行底块 |
| `fillSelected` / `nsFillSelected` | `#181818 @ 6%` | `#FFFFFF @ 10%` | 选中导航行、选中 `FlatTabs` 胶囊、次要按钮静息底、菜单高亮行、原文证据句底色 |
| `fillPressed` | `#181818 @ 8%` | `#FFFFFF @ 14%` | 控件按下态、菜单触发芯片展开态、次要按钮悬停/按下态 |
| `hairline` / `nsHairline` | `#E8E8ED` | `#2C2C2E` | `NSSplitView` `1px` 可拖拽分隔线、播放器进度条底轨、输入框非强调聚焦边 |
| `floatingHairline` | `#181818 @ 8%` | `#FFFFFF @ 10%` | 浮层容器 `1px` 细描边（内部用于 `floatingSurface`） |
| `floatingShadow` | `#181818 @ 8%` | `#000000 @ 32%` | 浮层唯一投影（`radius: 12`, `x: 0`, `y: 8`） |
| `chartMuted` | `#D2D2D7` | `#48484A` | 总览非当前科目趋势线、诊断图非最高柱条、对比表左侧 `2pt` 结构竖线 |
| `accent` / `nsAccent` | `#0071E3` | `#2997FF` | 全应用唯一强调色 |
| `accentTint` / `nsAccentTint` | `#0071E3 @ 8%` | `#2997FF @ 16%` | 当前播放脚本段落、当前定位提示底、强调态 `DSChip` 底色 |
| `accentHighlight` / `nsAccentHighlight` | `#0071E3 @ 15%` | `#2997FF @ 24%` | 划选高亮、作文/口语示范可收入高分短语底色 |
| `accentOnFill` | `#FFFFFF` | `#FFFFFF` | 实心强调主按钮前景文字与图标 |
| `accentOverlayHover` | `#000000 @ 8%` | `#000000 @ 8%` | 实心强调主按钮悬停压暗叠层 |
| `accentOverlayPressed` | `#000000 @ 16%` | `#000000 @ 16%` | 实心强调主按钮按下压暗叠层 |
| `mediaMat` | `#FFFFFF` | `#FFFFFF` | 非自适应纯白纸面底衬，专用于题图缩略块与放大预览画布，确保深色模式下黑字图表清晰可读 |
| `disabledOpacity` | `0.40` | `0.40` | 禁用态统一在前景色上叠加 `40%` 透明度，不新增灰阶 |

### 3.2 10% 强调色与四科、分数及正误语义映射

**强调色克制规则**：
- 单页最多 1 个实心 `DSPrimaryButton`（核心行动：开始巩固、存入、揭晓、重试）。
- 同屏 `accent` 文字聚焦于关键学习信号（总分、正确答案或行内改写、当前播放/选中科目曲线或最高柱条），不用于普通分区标题、默认选中胶囊或空闲图标。
- 选中导航与选中标签统一用 `fillSelected` 加 `bodyStrong`（`ink`）表达。

**四科与业务语义表达**：

| 语义场景 | 视觉表达规范 |
|---|---|
| **四科区分（总览趋势图与诊断图）** | 不为听/读/写/说分配 4 种彩色。当前选中科目趋势线使用 `accent`（`2pt`，下方叠 `4pt` `canvas` 断线桥避免与背景折线视觉粘连），并展示带 `canvas` 外环的节点圆点（`<= 20` 个点时全显，否则仅显末端）；其余 3 科使用 `chartMuted`（`1.5pt`）并保留末端锚点圆点。四科末端标签通过绘图区二维避让排布（避开折线、节点、彼此及图内目标虚线，同日同分于右侧栏纵向错位并辅以 `1pt` 短引线，仅在贴近右缘虚线或极密兜底时加 `canvas` 胶囊垫底）；横纵坐标刻度按可用像素宽度/高度自动抽稀，防止窄窗或大跨度下刻度重叠。选中指标下方展示 `2pt × 24pt` 的 `accent` 短线。左下两张诊断水平柱图保持纯非交互展示（最高值柱条用 `accent`，其余柱条用 `chartMuted`，不设行尾右箭头且不触发点击跳转）。 |
| **总分与单项达标状态** | 总览总分及作文/口语总分用 `focalTabular` + `accent`（待测时为 `inkSecondary`）；总览总分标签须写明实际折算套数（如 `总分 · 近 1 套完整四科`）。总览四科单项分低于当前阶段目标底线时用 `ink`（突出待提升短板），已达标时弱化为 `inkSecondary`。 |
| **客观题正误与蒙对（`AnswerDiffView`）** | 正确作答使用 `body` + `inkSecondary`；错题误答使用 `DS.TextMark.deleted`（`inkSecondary` 配 `1px` 删除线），经 `arrowRight5` 连接 `bodyStrong` + `accent` 的正确答案；蒙对（`is_guessed`）使用 `DS.TextMark.guessed`（`1px` 虚下划线 `inkSecondary`）并保持行尾 `messageQuestion` 激活可见。 |
| **写作与口语行内删改** | 删除片段使用 `DS.TextMark.deleted`（`inkSecondary` + 删除线），替换片段使用 `accent`，与客观题保持统一视觉语法。 |
| **原文定位与文本标记（`DS.TextMark`）** | 原文证据句使用 `nsFillSelected` 逐行字形边界高亮（上下各扩 `2pt`、`radius 0`，不侵入左侧 `48pt` 悬挂栏）。同一区间叠加多种下划线时，严格按优先级 `saved`（`1px` 实线 `accent`）> `paraphrase`（`1px` 点线，悬停 `accent` / 常规 `inkSecondary`）> `guessed`（`1px` 虚线 `inkSecondary`）解析；删除线独立生效。 |
| **提示、横幅与破坏性确认** | 错误横幅（`DSInlineBanner`）与 Toast（`DSStatusPill`）使用 `warning` / `infoCircle3` / `check` 图标配 `ink` 文字，不用红绿铺底。仅删除词句等不可逆操作交由系统 `confirmationDialog` 的 `.destructive` 角色渲染。 |

---

## 4. 对齐秩序、间距与布局网格

### 4.1 4pt 间距网格与固定尺寸（`DS.Space`）

除 `1px`/`2pt` 线型与图标光学修正外，所有边距、间距与控件尺寸均为 `4pt` 的倍数：

| Token | 数值 | 典型用途 |
|---|---|---|
| `s1` | `4pt` | 标签与数值垂直间距、列表行间微距、带图标按钮内图文间距、表头距首行 |
| `s2` | `8pt` | 图标与文字常规间距、菜单分组间隔、句级展开块距母句顶距、标签水平内边距 |
| `s3` | `12pt` | 行水平内边距、侧栏水平内边距、按钮常规水平内边距、对比表竖线与文本间距 |
| `s4` | `16pt` | 组内条目间距、主/次按钮水平内边距、气泡内边距、菜单勾选槽宽度 |
| `s6` | `24pt` | 工具栏水平内边距、窗格内区块间距、句级展开块内边距、客观题行距、Toast 边缩 |
| `s9` | `36pt` | 分栏窗格四周边距（`splitInset`）、弹窗内边距、表单区块间隔、图标悬挂槽宽 |
| `s12` | `48pt` | 单栏页面边距（`pageInset`）、总览大区与栏间距、原文/脚本左悬挂栏宽（`hangingGutter`） |
| `s16` | `64pt` | 空状态视觉中心留白、无卡片音频播放器标准高度（`AudioPlayerBarMetrics.standardHeight`） |

**固定控件与窗口骨架尺寸**：

| 元素 | Token / 数值 | 说明 |
|---|---|---|
| 侧栏宽度与顶部避让 | `sidebarWidth = 200pt`，`sidebarTopInset = 52pt` | 顶部留白避开 macOS 窗口控制按钮，侧栏与画布仅以 `surface` / `canvas` 色差分隔 |
| 侧栏导航行与列表行高 | `sidebarRowHeight = 40pt`，`listRowMinHeight = 40pt` | 导航行水平内边距 `12pt`，圆角 `r8` |
| 顶栏高度 | `toolbarHeight = 56pt` | `DSPageToolbar` 水平内边距 `24pt`，中槽通过 `ZStack` 真居中，底部可选 `2pt` `DSProgressHairline`；复盘顶栏四科分段始终居中，两侧控件在各自半边内收缩（窄窗时写作/口语只留总分，分项见悬停提示与「整场诊断」） |
| 按钮与菜单行高 | `primaryButtonHeight = 36pt`，`buttonHeight = 32pt`，`menuRowHeight = 32pt` | 紧凑主/次按钮高度回落至 `32pt` |
| 图标命中区与槽位 | `iconHitSize = 32pt`，`compactHitSize = 28pt`，`iconFrameSize = 24pt`，`iconSlotSize = 20pt`，`iconFlushSlotWidth = 16pt` | 行内小图标在布局上占 `16–20pt` 槽位、通过 `.overlay` 外扩至 `28–32pt` 点击热区 |
| 对齐固定列宽 | `qNumColumn = 32pt`，`optionKeyColumn = 32pt`，`hangingGutter = 48pt` | 题号、选项字母与原文段落/时间戳严格纵轴对齐 |

### 4.2 布局阅读宽与分栏规则（`DS.Layout`）

| Token | 数值 | 适用场景 |
|---|---|---|
| `proseMaxWidth` | `640pt` | 阅读/听力诊断正文、作文双栏、口语 Mode B 双栏、词句详情正文的最大舒适行宽 |
| `singleColumnMaxWidth` | `720pt` | 居中单栏页面与弹窗内容上限（如 `CaptureSheetView`） |
| `sprintStageMaxWidth` | `560pt` | 词句巩固冲刺中央舞台最大宽 |
| `reviewSplitRatio` | `0.5` | 听力、阅读、写作、口语共享 `ReviewSplitContainer` 默认等分比例 |

**关键对齐秩序约定**：
- **总览响应式网格**：单栏 `48pt` 四周边距；顶部 5 指标列在净宽 `>= 900pt` 时列距 `48pt`，窄宽收紧至 `24pt`；下方主诊断栏自适应 + `48pt` 间距 + `280pt` 备考闭环栏（`已刷题 → 待复盘 → 词句巩固`，其中 `待复盘` 在固定高度内滚动）；主诊断栏宽度 `< 560pt` 时，左下两张纯非交互水平诊断柱图（最高值柱条 `accent`、其余 `chartMuted`，无尾部右箭头或点击跳转）自动由并排切换为纵向堆叠。
- **客观题复盘左缘统一**：`QuestionReviewHeader` 移除前置状态图标列，每题从 `x = 0` 起排 `Q#`（`32pt` 等宽数字列）+ `AnswerDiffView`，下方诊断正文与同义替换表对齐同一 `x = 0` 排版主轴；`ViewThatFits` 在窄宽下自动将右侧错因芯片与操作簇折至次行。
- **同义替换与表达升档对比表（`ReviewComparisonTable`）**：左侧 `2pt` `chartMuted` 垂直结构线 + `12pt` 间距；`ParaphraseTableLayout` 计算跨行共享左列宽度（上限 `44%`，含表头时最小 `48pt`，窗格宽度 `< 320pt` 退化为上下堆叠），中间 `16pt` `arrowRight5` 全表同轴对齐，行尾保留 `16pt` 槽位供悬停显示收入按钮。
- **口语 Mode B 音频条等高对齐**：左右分栏 `50% / 50%`（最小宽 `380 / 380pt`），右栏 Meta 槽在左栏题干高度 `<= 72pt` 时镜像题干高度，保证左右两条 `64pt` `AudioPlayerBar` 顶边 `0px` 对齐。
- **句级展开块 1:3 邻近律（`ReviewSentenceRow`）**：展开态平涂 `surface` 圆角 `r12`（内边距 `24pt`），与上方母句间距 `8pt`（`s2`），与下方下一句保持更大视觉断距（非末行底部额外留白），建立清晰的归属关系。
- **可拖拽分栏线（`ReviewSplitContainer`）**：全应用唯一的 `1px` `hairline` 垂直分隔线，双击自动复位至默认比例并带 `0.18s` 过渡，拖拽后防抖写入 `UserDefaults`。

### 4.3 圆角刻度与同心原则（`DS.Radius`）

厚度不超过 `4pt` 的线型图元（进度线、音频轨道、柱图细条、选中短线）使用 `Capsule` 或圆头端点，不受以下组件圆角下限约束。所有常规组件圆角均从 5 档刻度选取，嵌套元素遵循同心公式 `concentric(outer, inset) = max(8, outer - inset)`：

| Token | 数值 | 组件映射 |
|---|---|---|
| `r8` | `8pt` | 按钮、`FlatTabs` 项、侧栏导航行、列表行、菜单行、`DSChip`、常规输入框、句行悬停底 |
| `r12` | `12pt` | `DesktopMenu` 面板、划词气泡、`DSStatusPill`、句级展开块、客观题选中底块、大号输入框 |
| `r16` | `16pt` | 弹窗内大块媒体预览画布（`ReviewImagePreviewSheet`） |
| `r24` | `24pt` | 模态弹窗容器（`CaptureSheetView`、题图放大预览弹窗） |
| `r40` | `40pt` | 预留全窗口级大圆角浮层 |

### 4.4 图标系统（`Reicon`）与动效时序（`DS.Motion`）

- **唯一图标源**：全应用禁止使用 `SF Symbols`（`Image(systemName:)`），全部图标由 `ReiconPaths.generated.swift`（基于 MIT 许可的 `reicon@1.2.6`）提供，现行注册 `37` 枚图标（`35` 枚 `stroke` 变体 + `2` 枚派生线形 `check` 与 `circleEmpty`），统一 `1.5pt` 圆头圆角纯描边渲染。
- **四档光学尺寸（`Reicon.OpticalSize`）**：
  - `.chevron`：`12pt` 透明框 / `11.5pt` 本体（菜单下拉、子菜单指示、跳转箭头）
  - `.inline`：`16pt` 透明框 / `14pt` 本体（行内文字按钮、菜单勾选槽、芯片前置图标、对比表箭头）
  - `.body`：`20pt` 透明框 / `15pt` 本体（与 `14pt` 正文同行的交互图标、勾选框、横幅与 Toast 图标）
  - `.standard`：`24pt` 透明框 / `18pt` 本体（侧栏导航、工具栏独立图标按钮、大号输入框图标）
- **核心导航与动作图标绑定**：侧栏主导航固定为 `总览`（`category`）、`刷题`（`edit`）、`复盘`（`clock2`）、`词句`（`frame5`），底部固定入口为 `设置`（`setting2`）；行内「收入词句」统一使用 `frame5`；写作「原题」触发器使用 `textalignLeft`。
- **动效与按意图显示时序**：
  - 基础过渡：`hover = 0.10s`，`reveal = 0.12s`，`select = 0.14s`，选中滑块 `tabIndicatorAnimation` 采用 `timingCurve(0.22, 1.0, 0.36, 1.0)`（`0.18s`）；全部动效严格响应系统 `accessibilityReduceMotion`。
  - `IntentReveal`：淡入 `120ms`，指针离开后延迟 `600ms` 再以 `160ms` 淡出，接近带外扩 `48pt`；`ScrollReadingFocusCoordinator` 在滚动期抑止显隐，滚动停止 `150ms` 后激活位于视口上 `1/3` 处的阅读焦点行。

### 4.5 桌面多级菜单与基础组件约定

- **多级菜单（`DesktopMenu`）**：以无边框子 `NSPanel` 承载，宽 `200–320pt`（按 `4pt` 取整）、最大高 `480pt`（超出内部滚动），外边距 `8pt`，行高 `32pt`，行内水平边距 `12pt`，分组间距 `8pt`（无分隔线），按需预留 `16pt` 勾选槽。子菜单通过 `DesktopMenuSafeAimGeometry` 维护安全三角（微抖死区 `2px`）避免斜向移动误关，支持环境变量 `IELTS_MENU_DEBUG=1` 叠绘调试三角。
- **统一基础原语**：分段切换一律使用无底轨无阴影的 `FlatTabs`；页面顶栏使用 `DSPageToolbar`；指标列使用 `DSMetricColumn`；单行输入使用 `DSInputField`（`.regular` `40pt / r8`、`.large` `48pt / r12`）；标签芯片使用 `DSChip`（`24pt` 或 `20pt` 高、`r8`）；错误/恢复横幅使用 `DSInlineBanner`；悬挂排版使用 `HangingIconRow` 与 `HangingKeyRow`。

---

## 5. 静态设计门禁（`tests/test_design_system_lint.py`）

仓库通过 `tests/test_design_system_lint.py`（默认严格模式）自动扫描 `app/Sources/App/*.swift`、`app/Sources/Views/**/*.swift`（豁免 `Views/DesignSystem/**`）与 `app/Sources/Web/KoolearnPurifier.swift`，持续守卫以下底线：

- 禁止硬编码系统字号、原生语义字体（`.font(.caption)` 等）、`.italic()`、`.monospaced()`、`.fontDesign(` 与直接调用 `Font.custom(`。
- 禁止使用 `SF Symbols` 与未注册图标。
- 禁止在 `DesignSystem/` 外使用内联 `.shadow(`、多色相系统色、`.tertiary`、裸黑白或 RGB 颜色构造。
- 禁止在 `DesignSystem/` 与 `Shared/Text/**` 外直接调用 `.underline(` / `.strikethrough(` 等裸文本修饰，统一经由 `DS.TextMark` 表达。
- 禁止 `< 8pt` 的组件圆角与非 `4pt` 网格倍数的 `padding` / `spacing` 字面量。
