# PPTX 閱讀功能：設計

## PPTX 結構

```
ppt/presentation.xml                    p:sldSz（投影片大小）、p:sldIdLst（順序）、p:defaultTextStyle
ppt/_rels/presentation.xml.rels         rId → slides/slideN.xml（Type 結尾 /slide）
ppt/slides/slideN.xml                   p:cSld/p:spTree：p:sp、p:pic、p:grpSp、p:graphicFrame
ppt/slides/_rels/slideN.xml.rels        圖片（/image）、版面配置（/slideLayout）
ppt/slideLayouts/slideLayoutN.xml       佔位符位置、lstStyle、bodyPr
ppt/slideLayouts/_rels/…rels            母片（/slideMaster）
ppt/slideMasters/slideMasterN.xml       佔位符位置、p:txStyles（titleStyle / bodyStyle / otherStyle）
```

座標單位為 EMU，1 pt = 12700 EMU。

## 架構

```
AppDelegate.showDocument
 ├─ .docx → DOCXReader.read → NSAttributedString → ReaderTextView（不變）
 └─ .pptx → PPTXReader.read → Deck → SlideDeckView
                                        └─ SlideCanvasView × N（每張投影片）
                                             ├─ NSTextView（每個文字框 / 表格儲存格）
                                             └─ SlideImageView（每張圖片）
```

捲動視窗的 `documentView` 依檔案類型切換為 `ReaderTextView` 或 `SlideDeckView`。

## 資料模型

```swift
struct SlideItem {            // 單位：投影片 pt
    enum Content { case text(NSAttributedString, insets: NSEdgeInsets, anchor: String, wrap: Bool), image(NSImage) }
    var frame: CGRect          // 外框
    var content: Content
    var bordered: Bool         // 表格儲存格畫格線
}
struct Slide { var items: [SlideItem] }
struct Deck { var size: CGSize; var slides: [Slide] }
```

## 解析（`PPTXReader`）

- PPTX 部分改用 Foundation 的 `XMLDocument`（DOM），因為需要在 slide / layout / master 之間交叉查詢；設定 `nodeLoadExternalEntitiesNever`。
- 共用 `DOCXReader` 的 `extract`、`relationships(at:typeSuffix:)`、`resolve`（改為 internal）。
- **佔位符繼承**：slide 的 `p:ph` 先用 `idx` 比對 layout 佔位符，找不到再用 `type`；再用正規化後的 type（`ctrTitle→title`、`subTitle/obj→body`）比對 master 佔位符。位置、`lstStyle`、`bodyPr` 依「shape → layout → master」順序取第一個有值的。
- **段落樣式串接**：`a:pPr` → shape `lstStyle` → layout → master 佔位符 → master `txStyles`（title / body / other）。非佔位符文字框改用 `presentation.xml` 的 `defaultTextStyle`。取用屬性：`algn`、`marL`、`indent`、`lnSpc`、`spcBef`、`defRPr`（`sz`、`b`、`i`）、`buNone` / `buChar` / `buAutoNum` / `buFont`。
- **項目符號**：Wingdings / Symbol 字型的符號改顯示為「•」；自動編號以 `1.`、`2.` 近似。
- **群組**：`a:xfrm` 的 `off/ext/chOff/chExt` 組成仿射轉換並逐層相乘。
- **表格**：`p:graphicFrame/p:xfrm` + `a:tbl`；欄寬 `a:gridCol w`、列高 `a:tr h`；`gridSpan` / `rowSpan` 合併，`hMerge` / `vMerge` 的儲存格略過。
- **字級**：`a:rPr sz` → 樣式串接的 `defRPr sz` → 18pt；乘上 `a:normAutofit fontScale`。

## 呈現

- `SlideDeckView`（flipped）：寬度跟隨捲動視窗，覆寫 `setFrameSize` 重新計算每張畫布位置與自身高度。
- `SlideCanvasView`（flipped）：`frame` 為縮放後大小、`bounds` 固定為投影片 pt 大小，**由 AppKit 縮放整個子視圖樹**，子視圖不必隨視窗大小重排。畫白底、細外框與表格格線。
- 文字框：不可編輯、可選取、透明背景的 `NSTextView`，`lineFragmentPadding = 0`；依 inset 內縮後計算文字高度，再依 `anchor`（t / ctr / b）決定 y 位置。`wrap="none"` 時不換行。文字顏色固定為黑色（明確 RGB 色除外），不受深色模式影響。
- 圖片：`SlideImageView`（`NSImageView` 子類），點選成為 first responder 並畫出選取框，`copy(_:)` 把原圖寫入剪貼簿。

## 與 v1 相比的程式變動

- 移除 v1 的 `PresentationParser`、`readPPTX`，以及 `DocumentXMLParser` 的 `prefix` 參數（還原為原始版本）。
- 保留 `RelationshipsParser` 的 `typeSuffix`、`DOCXReader` 抽出的共用函式、UI 與 `Info.plist` 變更。

## 已知限制

- 文字以系統字型排版，換行位置與原檔可能不同，文字可能稍微超出或未填滿原框。
- 不畫背景與形狀填色，白字搭配深色背景的設計會改以黑字顯示。

## v3：兩種模式並存

### 為什麼
- 實測 `QLPreviewView`：PPTX 由系統行程轉成 PDF 顯示（`QLPDFContainerView`，內部無子視圖），畫面與 Finder 預覽相同，但**無法選取或複製文字**，也拿不到轉換後的 PDF。
- 系統的轉換器 OfficeImport 是私有框架，不使用。

### 視圖結構
```
window.contentView
 ├─ NSScrollView（DOCX 的 ReaderTextView，或 PPTX 可複製模式的 SlideDeckView）
 └─ QLPreviewView（PPTX 原貌模式）
```
兩者都填滿內容區並自動縮放，以 `isHidden` 切換。

### AppDelegate
- 狀態：`currentPPTX: URL?`、`deck: Deck?`（延遲解析快取）、`mode: .original / .copyable`。
- 工具列：`NSToolbar` 放 `NSSegmentedControl`（Original | Copyable），開 DOCX 時隱藏工具列。
- 選單 View：`Original ⌘1`、`Copyable ⌘2`，以 `validateMenuItem` 只在 PPTX 時啟用。
- `copy(_:)` 放在 AppDelegate（responder chain 的最後一站）：原貌模式時跳出 sheet 提示並可直接切換；其他情況發出提示音。
- 切到可複製模式時若解析失敗，顯示錯誤並留在原貌模式。

### 可複製模式補強
- **裁切**：`blipFill/a:srcRect` 的 `l/t/r/b`（100000 = 100%）換算像素，以 `CGImage.cropping(to:)` 裁切，裁切後的圖保留原始解析度並用於複製。
- **表格列高**：先以 `NSLayoutManager` 量測每格文字高度（含上下邊界），列高取「XML 列高」與「所需高度」的最大值；跨列儲存格不足時加到最後一列。
- **字型**：串接 `a:rPr` 與 `defRPr` 的 `a:latin` / `a:ea` typeface；`+mn-lt`、`+mj-ea` 等主題字型由母片關聯的 theme（`/theme`）的 `fontScheme` 解析。文字含中日韓字元時優先用 `ea`，否則用 `latin`；字型未安裝時用系統字型。粗體以字型描述的 weight 特性設定，以支援只有單一變數字型檔的字型（如 Noto Sans TC）。

### v3 實作時的發現
- `QLPreviewView` 本身實作了 `copy:`，但不會寫入剪貼簿；因此以子類別 `OriginalPreviewView` 覆寫 `copy:`，轉給 AppDelegate 顯示提示。
- 使用者電腦上的 Noto Sans TC 只有 Regular 字重（無粗體檔、無可變字重軸），改以 `strokeWidth = -3` 模擬粗體，與 PowerPoint 的模擬粗體一致。
- Noto Sans TC 的自然行高約 1.45 × 字級，PowerPoint 單行間距為 1.2 × 字級；改以 `minimumLineHeight = maximumLineHeight` 固定行高，避免表格被撐出投影片。
