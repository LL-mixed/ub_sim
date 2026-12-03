# ub-smi：节点与超节点只读概览

在 UB 节点内执行 `ub-smi`，查看本机配置、UB 实体及端口、超节点成员、
当前节点位置、UB 内存和 URMA 能力。默认表格依次显示本节点、SuperPoD、UB 端口、
UB Memory 和 URMA。
`-q` 或 `--details` 展开完整连线、原始配置和采集结果。`--json` 输出结构化数据。

这是无第三方库依赖的 C 程序。运行不要求 Python、Node.js、jq、SSH 或后台服务。
读取公开 sysfs 属性通常不需要 root；UBSE 查询仍受部署环境的账号权限约束。

## 构建和运行

项目开发环境中交叉编译 AArch64 静态程序：

```sh
make -C guest-linux/aarch64/apps/ub_smi
```

产物为 `guest-linux/aarch64/out/ub-smi`。标准 `build_initramfs.sh` 同时构建并
打包 `/bin/ub-smi`，统一 openEuler demo 会将它部署到本次 guest 的 rootfs。
独立 `launch_oe_four_node_tmux.sh` 路径部署同一程序到 `/usr/bin/ub-smi`。
已经启动的旧 guest 需要复制新程序或重新启动；不需要修改基础 qcow2。

真实 openEuler 节点也可在本机编译安装：

```sh
make -C guest-linux/aarch64/apps/ub_smi CC=cc \
  CFLAGS='-O2 -std=c11 -Wall -Wextra -Werror' \
  OUTPUT=/tmp/ub-smi
sudo install -m 0755 /tmp/ub-smi /usr/local/bin/ub-smi
ub-smi
```

常用命令：

```sh
ub-smi
ub-smi -q
ub-smi --json
ub-smi --no-exec
ub-smi --timeout-ms 5000
```

## 如何读结果

- `Local node` 给出本机身份，成员表中的 `LOCAL` 标出本机位置。UBSE 可提供
  槽位和 master/standby/agent 角色，`-q` 可查看 GUID 和 bonding EID。
- `CPUs` 和 `RAM avail / total` 是本地 OS 暴露的 CPU 数和可用／总内存。
- `Members` 和 `Configured links` 给出拓扑数据源的成员和连线数。
  `Static hops` 是沿声明可用的连线计算的最少跳数。
- `Local UB ports` 的状态由本机驱动报告。`-q` 同时列出每条链路的
  `declared`（配置或管理面）和 `local-observed`（本机驱动）状态。
- `UB Memory` 从 UB 实体的 `mem_windows` 列出每个 decoder 的 cacheable 和
  non-cacheable 地址窗口范围。两种范围可覆盖相同地址，各自展示。
- `OBMM pools by NUMA` 从 `/sys/kernel/obmm_mempool/` 读取本地池的总量、
  用量、已清零可用量、待清零量和上限。部分属性要求 root 权限；缺失或
  读不到的数值显示 `unknown`，读取到的零显示 `0 B`。
- `Exported / Imported` 汇总 `/sys/devices/obmm/` 中本机导出和从远端导入
  的 OBMM 内存段。sysfs 枚举是非原子快照，枚举不完整时总量显示 `unknown`。
- `URMA`：设备声明的队列、消息大小、端口速率和 MTU 等能力。JSON 保留原始
  枚举；常见 openEuler 枚举同时给出可读标签。声明速率不是带宽测量结果。
- `Local services`：systemd 的 load/active/substate；服务进程存在与数据面可用
  是不同的观察。工具不启动流量测试。
- `unknown` 表示采集信息不足。表格中的 `~` 表示字段已缩短，`-q` 展开原值。

## 数据来源和覆盖范围

| 环境 | 成员和位置 | 全局连线 | 本机配置与能力 |
| --- | --- | --- | --- |
| 真实 UB + UBSE | `ubsectl display node/cluster` | `ubsectl display topo -t cpu` | UB/URMA sysfs、procfs、systemd |
| 项目 openEuler demo | 本次启动器显式传入的 node ID | 同一次运行使用的 topology INI | 相同的 sysfs/procfs 采集 |
| 没有全局数据源 | unknown | 仅展示本机可观察的实体和端口 | 仍然展示已知本机信息 |

真实 UBSE 的 topo 命令目前描述 CPU 静态连线，不覆盖所有 NPU、SSU、交换设备
和动态状态。因此硬件结果标记为 `reported-cpu-scope`，缺失信息标记 `partial`；
不会称为完整的全资源清单。远端健康和资源能力在没有采集证据时为 unknown。
模拟器的全图标记 `configured-only`，覆盖配置中间接连接和断开的节点。

默认枚举所有 `/sys/bus/ub/devices/*`，不依赖实体编号 `00001`。跨 QEMU 端口的
`neighbor=No Neighbor` 不会覆盖有效的 `neighbor_guid`。多控制器端口编号冲突
且无法唯一归属时，不把端口状态强行匹配到某条连线。

工具不会通过 IP 尾号或同名 hostname 猜测 node ID。模拟器身份优先级为
`--node`、本次部署的 `/etc/ub-smi/node-id`、显式 kernel cmdline
`ub_smi_node=`；真实硬件使用 UBSE 自节点查询，必要时按 GUID 匹配。

## 已运行的旧 demo

把 `ub-smi` 复制进旧 guest 即可继续读取已有的 `/etc/ub-inspect/` 和
`ub_inspect_node=`。也可以显式传入该次启动的拓扑与本机身份：

```sh
ub-smi --topology /path/to/ub_topology_four_node_full_mesh.ini --node nodeB
```

新启动的 openEuler demo 会自动部署 `/etc/ub-smi/topology.ini` 并传入本节点
身份。基础镜像里的历史拓扑不应作为新运行的证据。

## 离线诊断与自动化

```sh
ub-smi --root /path/to/capture --json
```

capture 按原路径保存 `proc/`、`sys/`、`etc/`、`dev/` 下所需内容。sysfs 符号链接
指向的内容应复制进 capture；指向 capture 外的链接不会被读取。此模式不执行
主机的任何外部工具。可选社区命令文本放在：

```text
run/ub-smi/ubsectl-node.txt
run/ub-smi/ubsectl-cluster.txt
run/ub-smi/ubsectl-topo.txt
run/ub-smi/services.txt
run/ub-smi/lsub.txt
run/ub-smi/urma-admin.txt
```

JSON `schema_version=1` 包含采集时间、模式、身份来源、覆盖范围、节点和边、
各设备的来源路径、能力、服务与采集器状态。`null` 表示未知；不是数值 0。
`reported_available` 和 `local_observed_state` 使用不同字段。
`ub_memory` 包含本机内存窗口字节数、各池的原始 sysfs 属性、OBMM 模块参数
及导出和导入计数与字节数。导出／导入汇总只在本机 OBMM 枚举完整时填充。
每条外部命令默认最多运行 2 秒、读取 1 MiB；失败不会阻止其余本机信息输出。
显式输入错误返回 2，标准输出写入失败返回 1，成功生成含未知项的报告返回 0。

## 测试与参考

轻量测试只生成夹具并编译小型 C 程序：

```sh
guest-linux/aarch64/scripts/run_ub_smi_tests.sh
```

完整回归及 QEMU 验收按照仓库规范在远端验证机执行。硬件形态夹具只验证接口
适配与展示逻辑，不能代替真实 UB 硬件验收。

- [openEuler UBSE CLI](https://docs.openeuler.org/zh/docs/24.03_LTS_SP3/unifiedbus/unifiedbus/ubse_cli_user_guide.html)
- [UnifiedBus OS 组件与工具](https://www.unifiedbus.com/en/software/ub-os-component)
- [openEuler ubutils / lsub](https://gitcode.com/openeuler/ubutils)
- [openEuler ubctl / fwctl](https://gitcode.com/openeuler/ubctl)
- [openEuler OBMM](https://gitcode.com/openeuler/obmm)
- [NVIDIA SMI CLI](https://docs.nvidia.com/deploy/nvidia-smi/)
