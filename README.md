# MCP 节点安装

在 MCP 网页添加主机后，准备好主机识别 ID 与节点 Token。安装需要在节点上以 root 执行。

| 部署 | 新装 | 已安装的节点升级 |
| --- | --- | --- |
| Docker，x86_64 | 在仓库目录执行 `./docker_go.sh`，选 `0` | 更新仓库后执行 `./docker_go.sh`，选 `1` |
| systemd，x86_64 / arm64 / armv7 | 执行 `bash gox.sh`，选 `0` | 执行 `bash gox.sh`，选 `1` |

Docker 安装和升级时会从 `docker/Dockerfile` 构建 Alpine 运行镜像。Xray 和静态 x86_64 v2scar 由仓库目录挂载。systemd 会优先使用 `V2SCAR_BIN_SOURCE` 指定的本地二进制，其次查找仓库的 `v2scar_alpine`（x86_64）或 `dist/v2scar_linuxarm64`、`dist/v2scar_linuxarmv7`。使用发布版的一键脚本时，需先上传对应架构的发布附件，也可用 `V2SCAR_RELEASE_BASE` 指定下载目录。

## 远程重启

- Docker 的 `mcpv2` 容器同时运行 Xray 和 v2scar。入口脚本收到 v2scar 的退出信号后关闭两个进程，Docker 按重启策略重新拉起容器。
- systemd 安装会为 `v2scar.service` 写入重启模式。收到请求后，由 systemd 重启 `v2scar.service` 和运行 Xray 的 `v2ray.service`。
- 安装要求 v2scar `0.0.23` 或以上的 `0.0.x` 版本。节点上报版本后网页才会显示手动重启按钮。节点在下一次同步时接收请求，重启期间连接会短暂中断。
- 安装时会保留 crontab 中已有的节点定时重启任务。缺少时会添加每周重启任务。

## 发布附件

默认发布目录为 `https://github.com/jackma778/shx/releases/download/v0.2`，包括 `gox.sh`、`v2scar_linux64`、`v2scar_linuxarm64`、`v2scar_linuxarmv7`。上传附件后可从该版本的发布页取用一键脚本。编译 v2scar 时使用 `CGO_ENABLED=0` 和 `GOOS=linux`，`GOARCH` 分别为 `amd64`、`arm64`、`arm`，armv7 另设 `GOARM=7`。

安装会写入含 Token 的本地 `.env`。提交 Git 时请只选择要发布的脚本和附件。

Xray 更新沿用 `v26.6.27`，压缩包按架构校验 [官方发布页](https://github.com/XTLS/Xray-core/releases/tag/v26.6.27) 提供的 SHA256。
