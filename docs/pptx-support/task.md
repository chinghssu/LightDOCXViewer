# PPTX 閱讀功能：任務

## v1（已完成，部分由 v2 取代）

- [x] `RelationshipsParser` 新增 `typeSuffix` 參數
- [x] `DOCXReader` 抽出 `extract` / `relationships` / `resolve`（v2 的 PPTXReader 共用）
- [x] `AppDelegate`：開啟對話框、選單、錯誤標題、歡迎訊息
- [x] `Info.plist` 新增 PPTX 文件類型
- [x] 7 種語言 README 更新

## v2 實作：照原位排版

- [x] T1 移除 v1 的 `PresentationParser`、`readPPTX`，`DocumentXMLParser` 還原
- [x] T2 新增資料模型 `SlideItem` / `Slide` / `Deck` 與 `XMLElement` 輔助函式
- [x] T3 新增 `PPTXReader`：投影片大小與順序、layout / master 佔位符繼承
- [x] T4 形狀走訪：`p:sp`、`p:pic`、`p:grpSp`（座標轉換）、`p:graphicFrame` 表格
- [x] T5 段落與文字樣式串接：字級、粗斜體、底線、對齊、縮排、項目符號、行距、自動調整字級
- [x] T6 新增 `SlideImageView`、`SlideCanvasView`、`SlideDeckView`
- [x] T7 `AppDelegate` 依副檔名切換 `documentView`
- [x] T8 README 的 PPTX 說明與限制改為 v2 行為

## v3 實作：兩種模式並存

- [x] Q1 `AppDelegate`：加入 `QLPreviewView`、工具列切換、View 選單 `⌘1` / `⌘2`、延遲解析
- [x] Q2 原貌模式 `⌘C` 提示 sheet（`QLPreviewView` 內建的 `copy:` 不會寫入剪貼簿，以子類別 `OriginalPreviewView` 轉送）
- [x] Q3 圖片 `srcRect` 裁切
- [x] Q4 表格列高自動撐高
- [x] Q5 原檔字型與主題字型
- [x] Q6 README（7 種語言）改為兩種模式說明
- [x] Q7 刪除暫存區的 Quick Look 測試 app

## 檢驗

- [x] V1 `bash build.command` 編譯成功、無警告
- [x] V2 用 python-pptx 產生測試簡報（標題 / 內文佔位符、文字框、圖片並排、群組、表格含合併儲存格），輸出各元素座標並與 python-pptx 讀到的座標比對
- [x] V3 開啟 DOCX，輸出與修改前相同
- [x] V4 損壞 / 非 ZIP 的 `.pptx` 會回報錯誤而非當機
- [ ] V5 實際開啟 app 截圖檢查畫面（請使用者確認）
- [ ] V6 點選圖片 `⌘C` 可貼到其他 app（請使用者確認）
- [x] V7 以參考簡報（261201攝影需求清單V2.pptx）渲染可複製模式：第 2 張表格不重疊、第 5 / 16 張裁切圖片比例正確、第 5 張不再字距撐開
- [ ] V8 原貌 / 可複製切換、開 DOCX 後工具列隱藏、原貌模式 `⌘C` 提示（請使用者確認）
