# 双节点 openEuler UMDK 验收

以下命令在已准备 guest 构建依赖的 AArch64 Linux 测试机上从仓库根目录执行。

```sh
guest-linux/aarch64/scripts/build_umdk_guest_bundle.sh
guest-linux/aarch64/scripts/build_guest_artifacts.sh
guest-linux/aarch64/scripts/build_qemu_binary.sh --with-obmm-tests
guest-linux/aarch64/scripts/run_ub_demo.sh \
  --guest-engine openEuler --open-euler-disk-image /path/to/rootfs.qcow2 \
  -- run_ub_dual_node_umdk.sh --use-prebuilt-qemu
```

已有客体产物遇到 virtio-net 模块缺失时，用 `ARTIFACT_SOURCE=native`
重建 guest 产物。运行入口接受 `--bundle DIR`，用于指定独立构建好的 bundle。

构建入口使用官方 UMDK `8ea80d2c35fd9312dd81ace11e2836a2665311ff`
和 libummu `58408c62e710b4ecd0565da98c462bdbd697d9b4`，在源码树外构建。
UMDK 版本由项目 guest 内核的 UBURMA ioctl ABI 决定。测试过的上游
`master` `538ec42e8c29461f17af1fcb8944b1aa893b29cc` 能创建设备上下文和队列，
但它为 `IMPORT_JETTY_EX` 增加了属性，当前 guest 内核在导入 Jetty 时会拒绝该请求。

每次运行启动两台 openEuler guest，使用独立的 qcow2 overlay、FM 目录和 QEMU
运行时目录。官方 `urma_sample` 通过两台 guest 之间的私有 virtio-net TCP 连接交换
EID、内存段和 Jetty 信息，SEND、WRITE 和 READ 经模拟 UB 链路传输。
正式验收检查两端样例退出、写入和读回字符串相等、服务端收到客户端消息，以及客户
端收到来自本轮服务端进程的响应。各节点的串口和 QEMU 日志保留在入口打印的目录中。

修复前，QEMU 把 WRITE 的远端内存段 TID `98` 当成 Jetty ID，并因不存在该
Jetty 丢弃写入。READ 使用同一个 TID，也因错误选择地址空间而失败。修复后，
QEMU 用请求的内存段 TID 执行严格的 UMMU 地址翻译。双节点实测远端写入和读回
各 160 字节，两个方向各收到 160 字节，读回和接收完成项状态为 `0`。
WRITE 的 CQE 由发送端生成，验收以远端读回相等确认实际落地。

本次范围是 `urma_sample` 默认 RM/RTP 模式、轮询完成队列和样例的普通内存段。

## 远端结果

- 标准 AArch64 native 构建生成 kernel 和 initramfs。归档包含 `failover.ko`、
  `net_failover.ko` 和 `virtio_net.ko`。
- 用新构建的 guest 产物和 QEMU 重跑，入口输出 `UMDK PASS`。两端样例正常退出，
  本轮 QEMU 进程、启动归档和 qcow2 overlay 已清理。
- `python3 -m unittest discover guest-linux/aarch64/tests` 通过 768 个用例。
- QEMU 的 UB、GSVA 和 OBMM 相关单元测试通过 57 个用例。
- 现有双节点 openEuler RPC 用例用同一套新产物复跑通过。
- Rust 全量回归仍有 `sim-uapi` 依赖兼容问题。仓库 PTO-ISA pin 下有 12 个
  DeepSeek 用例未通过，日志显示 Q8 算子编译触发 `Acc tile pitch mismatch`。
  使用 Simpler 自身的 PTO-ISA pin 后，这 12 个用例通过，FP4 和 FP8 GEMM
  两个用例的数值校验失败。FP4 和 FP8 两个用例均在仓库 PTO-ISA pin 下通过。
  其余 workspace crate 单独完整回归通过 798 个用例，6 个维持既有 ignored 状态。
