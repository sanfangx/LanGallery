# LanGallery — iOS 纯 SMB 专用图片浏览器（TrollStore）

专为局域网大规模图片库（万级图片 + GIF 动图）打造的纯原生 iOS SMB 图片浏览器，无需在电脑上安装任何服务端软件，直接通过 Windows / macOS / NAS 系统共享即可流畅看图。

## 核心特性

- **纯 SMB2/3 直连（AMSMB2 / libsmb2）**：控制连接与数据连接池隔离，锁屏切后台自动无感重连。
- **分级极速缩略图引擎**：
  - JPEG / HEIC / RAW：优先流式读取文件头 64KB–128KB 提取内嵌 EXIF 缩略图并立即中断后续下载。
  - GIF 动图：通过 `CGImageSourceCreateIncremental` 流式解析，首帧解码完成即终止传输，网格展示首帧 + `GIF` 徽章。
  - L1 内存 + L2 磁盘 LRU 持久化缓存，1 万张缩略图全部缓存仅约 250MB，二次打开秒开相册。
- **低内存流式 GIF 播放器**：全屏看图基于磁盘 `CGImageSource` + `CADisplayLink` 逐帧解码，超大 GIF 不爆内存不闪退。
- **无损保存系统相册**：通过 `PHAssetCreationRequest` 写入原始字节，保存 GIF 到系统相册完整保留动图属性。
- **原生相册级交互**：
  - 混合目录浏览（子文件夹高优封面卡片 + 经典网格），支持一键「平铺包含子文件夹图片」。
  - 双指捏合手势流畅切换 2–5 列网格，全屏支持双指缩放、双击放大、下拉手势关闭、底部原生相册风格缩略图滚动条与前后原图预加载。
  - 本地收藏夹支持同时收藏**文件夹**与**图片 / GIF**。

## 通过 GitHub Actions 编译 `.tipa`（无需 Mac）

1. 将本仓库推送到你的 GitHub 仓库（公开或私有仓库均可，支持 `main` / `master` 分支）。
2. 打开 GitHub 仓库的 **Actions** 页面，等待 **Build LanGallery (.tipa)** 自动运行完成（也可以点击 **Run workflow** 手动触发）。
3. 在构建详情页底部的 **Artifacts** 中下载 **`LanGallery-tipa`**，解压得到 `LanGallery.tipa`。
4. 将 `LanGallery.tipa` 传到 iPhone，直接用 **TrollStore** 打开安装即可（最低支持 **iOS 16.0**，兼容 iOS 16.0–17.0 巨魔设备）。

> 提示：推送 `v1.0.0` 格式的 Git Tag 时，工作流还会自动创建 GitHub Release 并附带 `LanGallery.tipa`。

## Windows 电脑开启 SMB 共享简明步骤

1. 在电脑上右键存放图片的文件夹 → **属性** → **共享** → **高级共享** → 勾选「共享此文件夹」并确认权限包含读取。
2. 打开 PowerShell 运行 `ipconfig`，记下局域网 IPv4 地址（通常为 `192.168.x.x`）。
3. 确保电脑和 iPhone 在同一局域网 Wi-Fi 下，打开 LanGallery → 右上角 **+** 添加服务器（或直接点击局域网自动发现的电脑名称），填入 Windows 登录用户名与密码即可连接。
