//==============================================================================
// dma_arbiter.v
//
// 四个 DMA 客户端共用一个写授权入口。每个客户端有 2 个待发槽位(见 dma_q2),
// 只有队首参与仲裁。
//
// 功能与协议约定:
//   1. 优先级表共 N_CLI 项(每项 PRIO_W 位, 数值越大优先级越高), 通过
//      tbl_commit 单拍"整版提交" tbl_prio(打包向量, 第 c 项位于 [c*PW +: PW])。
//      每个请求入队握手时把当时的表项快照进自己的槽位; 之后整版换表只影响
//      新入队请求, 已排队/已授权请求一律沿用接收时的优先级。
//   2. 仲裁规则(满足"等待上限 7"且允许提前服务):
//        - pass_cnt[c] 记录客户端 c 当前队首连续等待期间, 其他客户端已完成
//          (grant_valid & grant_ready 握手)的授权次数; 队首被授权消费或被
//          撤销换头时清零。
//        - 若存在 pass_cnt >= AGE_TRIG(默认 5) 的"老化"队首, 优先服务老化
//          队首; 多个老化队首取 pass_cnt 最大者, 计数相同按轮转扫描顺序。
//          该策略在 4 客户端下可严格保证任意队首的让过次数 <= STARVE_LIMIT(7)
//          (已用穷举抽象状态检查与随机周期模型验证; testbench 监视器持续核对)。
//        - 没有老化队首时, 按队首快照优先级取最高者; 同优先级按轮转
//          (RR: 从上次授权客户端的下一个开始扫描)。
//        - 这相当于在第 5 次让过后即提前改变顺序, 不必等到第 7 次。
//   3. 授权通道为 valid/ready:
//        - 无保持授权时, grant_valid 为仲裁结果组合输出;
//        - grant_valid 与 grant_ready 同拍握手 => 该请求授权完成并离队, 每请求
//          最多授权一次;
//        - grant_valid 有效而 grant_ready 为低(下游停收)时, 授权载荷锁入保持
//          寄存器, grant_valid/grant_client/grant_id/grant_prio 保持不变,
//          期间不进行新仲裁; ready 恢复后完成同一次授权。
//   4. 撤销 cancel_valid 为单拍命令, cancel_client/cancel_id 指定目标;
//      cancel_ack 为寄存应答(命令下一拍拉高), cancel_removed 表示是否真的移除。
//      撤销只能移除"尚未发出授权"的请求: 与授权同拍相撞的队首、以及授权保持
//      中的队首均不可撤(cancel_removed=0); 同客户端次槽(从未参与授权)可撤。
//
//   全同步可综合 RTL, 无 latch。
//==============================================================================
`timescale 1ns/1ps

module dma_arbiter #(
  parameter integer ID_W         = 8,    // 请求号位宽(测试用本地单调号)
  parameter integer PRIO_W       = 2,    // 优先级位宽(0..3)
  parameter integer N_CLI        = 4,    // DMA 客户端数
  parameter integer STARVE_LIMIT = 7,    // 等待上限: 最多让其他客户端成功授权 7 次
  parameter integer AGE_TRIG     = 5,    // 提前老化触发值(<= STARVE_LIMIT 即可,
                                         // 配合 max-count 排空保证硬上限)
  parameter integer PASS_W       = 8     // 让过计数位宽
)(
  input  wire                       clk,
  input  wire                       rst_n,

  // 优先级表整版切换
  input  wire                       tbl_commit,
  input  wire [N_CLI*PRIO_W-1:0]    tbl_prio,
  output wire [N_CLI*PRIO_W-1:0]    tbl_out,      // 当前表(供检查)

  // 四路入队(每路 2 槽)
  input  wire [N_CLI-1:0]           enq_valid,
  output wire [N_CLI-1:0]           enq_ready,
  input  wire [N_CLI*ID_W-1:0]      enq_id,       // 第 c 路位于 [c*ID_W +: ID_W]

  // 撤销命令(单拍选通 + 寄存应答)
  input  wire                       cancel_valid,
  input  wire [1:0]                 cancel_client,
  input  wire [ID_W-1:0]           cancel_id,
  output reg                        cancel_ack,
  output reg                        cancel_removed,
  output wire                       cancel_will_remove,  // 本拍撤销判定(组合, 与寄存结果同源)

  // 共享写授权通道(下游)
  output wire                       grant_valid,
  input  wire                       grant_ready,
  output wire [1:0]                 grant_client,
  output wire [ID_W-1:0]           grant_id,
  output wire [PRIO_W-1:0]         grant_prio,

  // 状态/观测
  output wire [N_CLI-1:0]           head_vld,
  output wire [N_CLI-1:0]           aged,         // pass_cnt >= AGE_TRIG
  output wire [N_CLI*PASS_W-1:0]    pass_cnt_out,
  output wire [N_CLI*ID_W-1:0]      head_id_out,
  output wire [N_CLI*PRIO_W-1:0]    head_prio_out,
  output wire                       grant_hold_dbg
);

  //--------------------------------------------------------------------------
  // 内部状态
  //--------------------------------------------------------------------------
  reg [PRIO_W-1:0] prio_tbl [0:N_CLI-1];
  reg [PASS_W-1:0] pass_cnt [0:N_CLI-1];
  reg [1:0]        rr_ptr;                 // 上一次完成授权的客户端

  reg              grant_hold;              // 授权已发出、等待下游接收
  reg [1:0]        hold_c;
  reg [ID_W-1:0]   hold_id;
  reg [PRIO_W-1:0] hold_prio;

  wire [N_CLI-1:0]           q_head_v;
  wire [N_CLI*ID_W-1:0]      q_head_id;
  wire [N_CLI*PRIO_W-1:0]    q_head_prio;
  wire [N_CLI-1:0]           q_enq_ready;
  wire [N_CLI-1:0]           q_cancel_match;
  wire [N_CLI-1:0]           q_cancel_head_rm;
  wire [N_CLI-1:0]           q_head_locked;
  wire [N_CLI-1:0]           q_grant_take;

  integer k;

  // 轮转扫描序号: 从 base 的下一个客户端开始, 偏移 off
  function [1:0] rot_scan;
    input [1:0] base;
    input integer off;
    begin
      rot_scan = base + off[1:0] + 2'd1;
    end
  endfunction

  //--------------------------------------------------------------------------
  // 四个深度-2 队列
  //--------------------------------------------------------------------------
  genvar g;
  generate
    for (g = 0; g < N_CLI; g = g + 1) begin : g_q
      dma_q2 #(
        .ID_W   (ID_W),
        .PRIO_W (PRIO_W)
      ) u_q (
        .clk             (clk),
        .rst_n           (rst_n),
        .enq_valid       (enq_valid[g]),
        .enq_ready       (q_enq_ready[g]),
        .enq_id          (enq_id[g*ID_W +: ID_W]),
        .enq_prio        (prio_tbl[g]),
        .cancel_v        (cancel_valid && (cancel_client == g[1:0])),
        .cancel_id       (cancel_id),
        .cancel_match    (q_cancel_match[g]),
        .cancel_head_rm  (q_cancel_head_rm[g]),
        .head_locked     (q_head_locked[g]),
        .grant_take      (q_grant_take[g]),
        .head_valid      (q_head_v[g]),
        .head_id         (q_head_id[g*ID_W +: ID_W]),
        .head_prio       (q_head_prio[g*PRIO_W +: PRIO_W]),
        .qcount          ()
      );

      assign enq_ready[g]            = q_enq_ready[g];
      assign head_vld[g]            = q_head_v[g];
      assign head_id_out[g*ID_W +: ID_W]     = q_head_id[g*ID_W +: ID_W];
      assign head_prio_out[g*PRIO_W +: PRIO_W] = q_head_prio[g*PRIO_W +: PRIO_W];
      assign tbl_out[g*PRIO_W +: PRIO_W]     = prio_tbl[g];
      assign pass_cnt_out[g*PASS_W +: PASS_W] = pass_cnt[g];
      assign aged[g] = q_head_v[g] && (pass_cnt[g] >= AGE_TRIG);

      // 队首锁定: 本拍组合仲裁正把它作为授权对象(尚未进入保持也在此窗口),
      // 或授权保持寄存器正持有它。锁定期间撤销队首一律不允许。
      assign q_head_locked[g] =
          (grant_hold && (hold_c == g[1:0])) ||
          (!grant_hold && win_v && (win_c == g[1:0]));

      // 本客户端队首的授权在本拍握手完成
      assign q_grant_take[g] = grant_fire && (grant_client == g[1:0]);
    end
  endgenerate

  //--------------------------------------------------------------------------
  // 组合仲裁器
  //--------------------------------------------------------------------------
  reg [1:0]         win_c;
  reg               win_v;
  reg [PRIO_W-1:0]  best_prio;
  reg [PASS_W-1:0]  best_pass;
  reg               found;
  integer           i;
  reg [1:0]         c;

  always @* begin
    win_v     = 1'b0;
    win_c     = 2'd0;
    best_pass = {PASS_W{1'b0}};

    // 第一优先级: 老化队首(等待上限保护)。计数最大者胜, 同计数按轮转扫描。
    for (i = 0; i < N_CLI; i = i + 1) begin
      c = rot_scan(rr_ptr, i);
      if (q_head_v[c] && (pass_cnt[c] >= AGE_TRIG)) begin
        if (!win_v || (pass_cnt[c] > best_pass)) begin
          win_v     = 1'b1;
          win_c     = c;
          best_pass = pass_cnt[c];
        end
      end
    end

    // 第二优先级: 未老化时, 快照优先级最高者
    if (!win_v) begin
      best_prio = {PRIO_W{1'b0}};
      found     = 1'b0;
      for (i = 0; i < N_CLI; i = i + 1) begin
        if (q_head_v[i] &&
            (!found || (q_head_prio[i*PRIO_W +: PRIO_W] > best_prio))) begin
          best_prio = q_head_prio[i*PRIO_W +: PRIO_W];
          found     = 1'b1;
        end
      end

      // 同优先级轮转
      for (i = 0; i < N_CLI; i = i + 1) begin
        c = rot_scan(rr_ptr, i);
        if (!win_v && q_head_v[c] &&
            (q_head_prio[c*PRIO_W +: PRIO_W] == best_prio)) begin
          win_v = 1'b1;
          win_c = c;
        end
      end
    end
  end

  //--------------------------------------------------------------------------
  // 授权通道输出: 保持期间输出保持寄存器, 否则输出当拍仲裁结果
  //--------------------------------------------------------------------------
  assign grant_valid     = grant_hold || win_v;
  assign grant_client    = grant_hold ? hold_c   : win_c;
  assign grant_id        = grant_hold ? hold_id  : q_head_id[win_c*ID_W +: ID_W];
  assign grant_prio      = grant_hold ? hold_prio : q_head_prio[win_c*PRIO_W +: PRIO_W];
  assign grant_hold_dbg = grant_hold;

  wire grant_fire = grant_valid && grant_ready;

  // 撤销在本拍的组合判定(顶层寄存的 cancel_removed 在同一时钟沿采样同一表达式)
  assign cancel_will_remove = cancel_valid && q_cancel_match[cancel_client];

  //--------------------------------------------------------------------------
  // 时序: 表切换 / 等待计数 / 轮转指针 / 授权保持 / 撤销应答
  //--------------------------------------------------------------------------
  always @(posedge clk) begin
    if (!rst_n) begin
      grant_hold   <= 1'b0;
      hold_c       <= 2'd0;
      hold_id      <= {ID_W{1'b0}};
      hold_prio    <= {PRIO_W{1'b0}};
      rr_ptr       <= 2'd0;
      cancel_ack   <= 1'b0;
      cancel_removed <= 1'b0;
      for (k = 0; k < N_CLI; k = k + 1) begin
        prio_tbl[k] <= {PRIO_W{1'b1}};   // 复位默认全部最高(测试会立刻整版提交)
        pass_cnt[k] <= {PASS_W{1'b0}};
      end
    end else begin
      // 1) 优先级表整版切换(同一拍锁存全部 4 项)
      if (tbl_commit) begin
        for (k = 0; k < N_CLI; k = k + 1)
          prio_tbl[k] <= tbl_prio[k*PRIO_W +: PRIO_W];
      end

      // 2) 撤销命令应答(命令在本拍被采样, 应答下一拍可见)
      cancel_ack     <= cancel_valid;
      cancel_removed <= cancel_valid && q_cancel_match[cancel_client];

      // 3) 各队首的"让过授权"计数
      for (k = 0; k < N_CLI; k = k + 1) begin
        if (q_grant_take[k]) begin
          // 本客户端队首刚被授权消费: 次槽成为新队首, 计数重新开始
          pass_cnt[k] <= {PASS_W{1'b0}};
        end else if (cancel_valid && (cancel_client == k[1:0]) &&
                     q_cancel_head_rm[k]) begin
          // 本客户端队首被撤销: 次槽成为新队首, 计数重新开始
          pass_cnt[k] <= {PASS_W{1'b0}};
        end else if (grant_fire && q_head_v[k]) begin
          // 其他客户端完成一次成功授权, 本队首让过一次(饱和到 PASS_W 全 1)
          if (pass_cnt[k] == {PASS_W{1'b1}})
            pass_cnt[k] <= pass_cnt[k];
          else
            pass_cnt[k] <= pass_cnt[k] + 1'b1;
        end
      end

      // 4) 轮转指针跟随最近一次完成授权的客户端
      if (grant_fire)
        rr_ptr <= grant_client;

      // 5) 授权保持 FSM: 下游停收时锁存并保持授权载荷
      if (grant_hold) begin
        if (grant_ready)
          grant_hold <= 1'b0;                 // 保持中的授权完成
      end else if (win_v && !grant_ready) begin
        grant_hold <= 1'b1;                 // 授权已发出但下游未收: 锁存
        hold_c     <= win_c;
        hold_id    <= q_head_id[win_c*ID_W +: ID_W];
        hold_prio  <= q_head_prio[win_c*PRIO_W +: PRIO_W];
      end
      // win_v && grant_ready: 当拍直接握手完成, 无需保持
    end
  end

endmodule
