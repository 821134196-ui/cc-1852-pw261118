//==============================================================================
// tb_cap7.v —— 等待上限"第 7 次"边界的定向自检子测试。
//
// 用 AGE_TRIG=7 参数单独例化一份 dma_arbiter(字面阈值配置):
//   * c0/c1/c2 为最高优先级 3, 由三个计数器驱动的生成器持续灌入本地单调号,
//     保证仲裁期间高优先级队首始终存在(制造连续竞争);
//   * 等高优先级队首全部就位后, 再把唯一的低优先级队首 c3/id=77 入队,
//     并以当时的全局 grant 计数作为标记 mark;
//   * 从握手序列检查 mark 之后的前 7 次成功授权全部来自 c0/c1/c2(且三个
//     客户端都出现, 即真实轮转竞争), 第 8 次必须是 c3/id=77;
//   * c3 被授权当拍(DUT 计数更新前采样) pass_cnt[3] 必须恰好为 7;
//   * 全程 DUT 让过计数不得超过 7; 回执不得重复。
//
// 这样避免了旧脚本"星客在高优先级流量建立前被单独仲裁"的对齐竞争。
// 本模块与主 TB 并行运行(共用时钟/复位), 结果通过 done/errors 汇报顶层。
// 纯行为级激励与监视, 无预录波形、无厂商 IP。
//==============================================================================
`timescale 1ns/1ps

module tb_cap7 #(
  parameter integer ID_W = 8,
  parameter integer PW   = 2
)(
  input  wire       clk,
  input  wire       rst_n,
  output reg        done,
  output integer    errors
);

  localparam integer CAP   = 7;
  localparam integer NFLOOD = 16;   // 每个高优先级客户端的持续流量条数

  reg [3:0]                 ev;
  reg [ID_W-1:0]            eid [0:3];
  wire [4*ID_W-1:0]         enq_id = {eid[3], eid[2], eid[1], eid[0]};

  reg                       tbl_commit;
  reg [4*PW-1:0]            tbl_prio;

  reg                       cancel_valid;
  reg [1:0]                 cancel_client;
  reg [ID_W-1:0]            cancel_id;
  wire                      cancel_ack;
  wire                      cancel_removed;
  wire                      cancel_will_remove;

  reg                       grant_ready;
  wire                      grant_valid;
  wire [1:0]                grant_client;
  wire [ID_W-1:0]           grant_id;
  wire [PW-1:0]             grant_prio;

  wire [3:0]                head_vld;
  wire [3:0]                aged;
  wire [31:0]               pass_cnt_out;
  wire [4*ID_W-1:0]         head_id_out;
  wire [4*PW-1:0]           head_prio_out;
  wire                      grant_hold_dbg;
  wire [4*PW-1:0]           tbl_out;
  wire [3:0]                enq_ready;

  integer                   id_next [0:3];

  // 监视器累计的握手回执序列(容量足够容纳洪泛 + 边界序列)
  integer                   g_count;
  reg [1:0]                 gc_seq [0:255];
  reg [ID_W-1:0]            gid_seq [0:255];
  reg                       cap_seen [0:1023];   // {client,id} 重复回执检查
  integer                   pc_starver;
  integer                   mon_cap_viol;
  integer                   cap_dup;

  dma_arbiter #(
    .ID_W        (ID_W),
    .PRIO_W      (PW),
    .STARVE_LIMIT(CAP),
    .AGE_TRIG    (CAP),     // 本边界子测试使用字面阈值 7
    .PASS_W      (8)
  ) u_dut7 (
    .clk              (clk),
    .rst_n            (rst_n),
    .tbl_commit       (tbl_commit),
    .tbl_prio         (tbl_prio),
    .tbl_out          (tbl_out),
    .enq_valid        (ev),
    .enq_ready        (enq_ready),
    .enq_id           (enq_id),
    .cancel_valid      (cancel_valid),
    .cancel_client    (cancel_client),
    .cancel_id        (cancel_id),
    .cancel_ack       (cancel_ack),
    .cancel_removed   (cancel_removed),
    .cancel_will_remove(cancel_will_remove),
    .grant_valid      (grant_valid),
    .grant_ready      (grant_ready),
    .grant_client     (grant_client),
    .grant_id         (grant_id),
    .grant_prio       (grant_prio),
    .head_vld         (head_vld),
    .aged             (aged),
    .pass_cnt_out     (pass_cnt_out),
    .head_id_out      (head_id_out),
    .head_prio_out    (head_prio_out),
    .grant_hold_dbg   (grant_hold_dbg)
  );

  //--- 监视器: 只从握手累计 ---------------------------------------------------
  always @(posedge clk) begin
    if (rst_n && grant_valid && grant_ready) begin
      if (g_count < 256) begin
        gc_seq[g_count]  <= grant_client;
        gid_seq[g_count] <= grant_id;
      end
      g_count <= g_count + 1;

      // 授权当拍、DUT 计数更新前的让过计数(即本次服务所兑现的等待次数)
      if (grant_client == 2'd3)
        pc_starver <= pass_cnt_out[3*8 +: 8];

      // 重复回执台账
      if (cap_seen[grant_client*256 + grant_id[7:0]] === 1'b1)
        cap_dup = cap_dup + 1;
      else
        cap_seen[grant_client*256 + grant_id[7:0]] = 1'b1;

      if (pass_cnt_out[0*8 +: 8] > CAP || pass_cnt_out[1*8 +: 8] > CAP ||
          pass_cnt_out[2*8 +: 8] > CAP || pass_cnt_out[3*8 +: 8] > CAP)
        mon_cap_viol = mon_cap_viol + 1;
    end
  end

  task automatic commit_table(input [4*PW-1:0] t);
    begin
      @(negedge clk);
      tbl_prio   = t;
      tbl_commit = 1'b1;
      @(negedge clk);
      tbl_commit = 1'b0;
    end
  endtask

  task automatic send_enq(input integer c, input [ID_W-1:0] id);
    begin
      @(negedge clk);
      ev[c] = 1'b1;
      eid[c] = id;
      @(posedge clk);
      while (!(ev[c] && enq_ready[c])) @(posedge clk);
      @(negedge clk);
      ev[c] = 1'b0;
    end
  endtask

  // 计数器驱动的单路持续流量(单调请求号)
  task automatic gen_flood(input integer c, input integer n);
    integer i;
    begin
      for (i = 0; i < n; i = i + 1) begin
        send_enq(c, id_next[c][ID_W-1:0]);
        id_next[c] = id_next[c] + 1;
      end
    end
  endtask

  task automatic wait_count(input integer n, input integer maxcyc,
                            output integer timed_out);
    integer to;
    begin
      to = 0; timed_out = 0;
      while (g_count < n && to < maxcyc) begin
        @(posedge clk); #1;
        to = to + 1;
      end
      if (g_count < n) timed_out = 1;
    end
  endtask

  // 打包优先级表: 第 c 项在低位
  function [4*PW-1:0] pack_tbl;
    input [PW-1:0] p0;
    input [PW-1:0] p1;
    input [PW-1:0] p2;
    input [PW-1:0] p3;
    begin
      pack_tbl = {p3, p2, p1, p0};
    end
  endfunction

  initial begin : cap7_main
    integer i, mark, to, timed_out;
    integer off, found_off, seen0, seen1, seen2;
    errors = 0; done = 1'b0;
    g_count = 0; pc_starver = -1; mon_cap_viol = 0; cap_dup = 0;
    ev = 4'b0000;
    tbl_commit = 1'b0; tbl_prio = 0;
    cancel_valid = 1'b0; cancel_client = 2'd0; cancel_id = 8'd0;
    grant_ready = 1'b1;
    id_next[0] = 8'd10; id_next[1] = 8'd20;
    id_next[2] = 8'd30; id_next[3] = 8'd78;
    for (i = 0; i < 4; i = i + 1) eid[i] = 8'd0;
    for (i = 0; i < 1024; i = i + 1) cap_seen[i] = 1'b0;

    wait (rst_n === 1'b1);
    repeat (3) @(posedge clk);

    // c0/c1/c2 = 最高优先级 3; c3 = 最低 0
    commit_table(pack_tbl(2'd3, 2'd3, 2'd3, 2'd0));

    // 先建立三路高优先级持续竞争(后台洪泛), 保证星客入队时高队首恒在
    fork
      gen_flood(0, NFLOOD);
      gen_flood(1, NFLOOD);
      gen_flood(2, NFLOOD);
    join_none

    // 等三路高队首全部可见, 再多等几拍让次槽也填上
    to = 0;
    while ((head_vld[0] !== 1'b1 || head_vld[1] !== 1'b1 ||
            head_vld[2] !== 1'b1) && to < 200) begin
      @(posedge clk); #1; to = to + 1;
    end
    repeat (3) @(posedge clk);

    // 唯一长期等待的低优先级队首: 在高流量已存在时入队
    send_enq(3, 8'd77);
    mark = g_count;   // 该入队沿及其之前的授权不计入边界序列

    $display("[CAP7 ] boundary mark=%0d (grants before starver enqueue)", mark);

    // 等待 mark 之后的 8 次授权
    wait_count(mark + CAP + 1, 800, timed_out);
    if (timed_out) begin
      $display("[CAP7 ] ERROR: timeout waiting for %0d post-mark grants (g_count=%0d)",
               CAP + 1, g_count);
      errors = errors + 1;
    end
    repeat (2) @(posedge clk); #1;

    // 打印 mark 之后的完整序列供波形/日志核对
    $write("[CAP7 ] post-mark grant sequence:");
    for (off = 0; off < (g_count - mark) && off < 20; off = off + 1)
      $write(" #%0d=c%0d/id%0d", off, gc_seq[mark+off], gid_seq[mark+off]);
    $display("");

    //--- 逐项/上限核对 -------------------------------------------------------
    seen0 = 0; seen1 = 0; seen2 = 0; found_off = -1;
    for (off = 0; off < CAP; off = off + 1) begin
      if (mark + off >= g_count) begin
        $display("[CAP7 ] ERROR: missing post-mark grant offset %0d", off);
        errors = errors + 1;
      end else if (gc_seq[mark+off] == 2'd3) begin
        $display("[CAP7 ] ERROR: starver c3 granted at bypass offset %0d (id=%0d)",
                 off, gid_seq[mark+off]);
        errors = errors + 1;
      end else begin
        if (gc_seq[mark+off] == 2'd0) seen0 = 1;
        if (gc_seq[mark+off] == 2'd1) seen1 = 1;
        if (gc_seq[mark+off] == 2'd2) seen2 = 1;
      end
    end

    // c3/id77 必须恰为第 8 次(偏移 7)
    if (mark + CAP < g_count) begin
      if (gc_seq[mark+CAP] !== 2'd3 || gid_seq[mark+CAP] !== 8'd77) begin
        $display("[CAP7 ] ERROR: 8th post-mark grant c=%0d id=%0d expected c=3 id=77",
                 gc_seq[mark+CAP], gid_seq[mark+CAP]);
        errors = errors + 1;
      end
    end
    // 同时在整个序列中定位 c3/id77 的实际偏移(防御性诊断)
    for (off = CAP; off < (g_count - mark) && off < 64; off = off + 1) begin
      if (gc_seq[mark+off] == 2'd3 && gid_seq[mark+off] == 8'd77)
        found_off = off;
    end
    if (found_off !== CAP) begin
      $display("[CAP7 ] ERROR: c3/id77 service offset=%0d expected %0d", found_off, CAP);
      errors = errors + 1;
    end

    if (!seen0 || !seen1 || !seen2) begin
      $display("[CAP7 ] ERROR: RR contention incomplete in first 7: seen c0=%0d c1=%0d c2=%0d",
               seen0, seen1, seen2);
      errors = errors + 1;
    end
    if (pc_starver !== CAP) begin
      $display("[CAP7 ] ERROR: starver pass count at service=%0d expected %0d",
               pc_starver, CAP);
      errors = errors + 1;
    end
    if (mon_cap_viol !== 0) begin
      $display("[CAP7 ] ERROR: cap counter exceeded %0d during run (%0d)",
               CAP, mon_cap_viol);
      errors = errors + 1;
    end
    if (cap_dup !== 0) begin
      $display("[CAP7 ] ERROR: duplicate grant receipts detected (%0d)", cap_dup);
      errors = errors + 1;
    end

    if (errors == 0)
      $display("[CAP7] PASSED: exactly 7 high-priority bypass grants then c3/id77 served (pass=7)");
    else
      $display("[CAP7] FAILED: %0d error(s)", errors);
    done = 1'b1;
  end

endmodule
