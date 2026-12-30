# KOMBO 2027 新年刮刮樂登記網站（v1.0.3）

| 檔案 | 用途 |
|---|---|
| index.html | 客人看到的登記網站 |
| admin.html | 後台（網址最後加 /admin.html） |
| config.js | Supabase 連線設定，只需改這一個 |
| setup.sql | 資料庫設定，貼到 Supabase 執行 |
| logo.png | LOGO |
| goat.png | 首頁刮刮卡的羊圖案 |

## 上線步驟
1. Supabase 開新專案，SQL Editor 貼上 setup.sql 全文並執行
2. Authentication → Users 新增後台帳號；並關閉公開註冊
3. SQL Editor 執行（換成自己的 Email）：
   `insert into public.admins select id from auth.users where email = '你的Email';`
4. 把 Project URL 和 publishable（或 anon）key 填進 config.js。**不要**使用 secret／service_role key
5. GitHub 開新 repo，上傳全部檔案，Settings → Pages 選 main 分支
6. 登入後台，複製預演連結走一遍，再按「清空預演資料」
