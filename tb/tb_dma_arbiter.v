//==============================================================================
// tb_dma_arbiter.v —— dma_arbiter 自检 testbench(顶层)
//
// 覆盖验收波形(全部由计数器/节拍驱动, 无预录波形、无厂商 IP):
//   阶段 A 持续竞争: 四路客户端用各自单调请求号持续灌入, 队列长期非空,
//                    监视器从 grant 握手累计每个队首让过的成功授权;
//   阶段 B 多个低优先级请求同时到达: 同一下降沿三路低优先级入队, 高优先级
//                    客户端持续竞争, 核对"高优先级先发 + 老化提前兑现上限";
//   阶段 C 背压期间换表 + 撤销撞上保持中的授权: 在指定节拍拉低 grant_ready,
//                    授权锁存保持; 指定节拍整版换表; 再在指定节拍撤销该授权;
//                    核对保持载荷(含接收时优先级快照)不变、换表后 tbl_out 更新、
//                    撤销被拒、授权最终只完成一次;
//   阶段 D 撤销撞上当拍授权(ready=1): 指定节拍对"当前正在仲裁出的队首"发起
//                    撤销, 核对授权优先、撤销失败、逐项回执唯一; 另做一次
//                    "撤销与他人授权同拍但目标是另一队首"的成功撤销。
//   另例化 tb_cap7: AGE_TRIG=7 配置下的精确七次边界子测试。
//
// 监视器职责:
//   - 从 enq/grant 握手建立四路 FIFO 参考模型与 {client,id} 回执台账;
//   - 每次 grant 核对: 已入队、未重复授权、符合该客户端 FIFO 顺序;
//   - 从握手累计每个当前队首的让过授权数, 硬上限 STARVE_LIMIT=7;
//   - 每个直接授权周期按 DUT 状态输出独立复算仲裁规则并比对胜者;
//   - 每拍 #2 比对 DUT pass_cnt_out 与监视器计数, 并检查硬件计数不越界。
//==============================================================================
`timescale 1ns/1ps

module tb_dma_arbiter;

  localparam integer ID_W         = 8;
  localparam integer PW           = 2;
  localparam integer N_CLI       = 4;
  localparam integer STARVE_LIMIT = 7;
  localparam integer AGE_TRIG     = 5;   // 与 RTL 默认值一致
  localparam integer PASS_W       = 8;
  localparam integer MAX_Q        = 128;

  //--- 时钟/复位/节拍计数 -----------------------------------------------------
  reg clk;
  reg rst_n;
  initial clk = 1'b0;
  always #5 clk = ~clk;                 // 10 ns 周期

  integer beat = 0;                    // 下降沿节拍计数(事件驱动对齐用)
  always @(negedge clk) beat = beat + 1;

  integer pc = 0;                      // 上升沿计数
  always @(posedge clk) pc = pc + 1;

  //--- DUT0(默认参数: AGE_TRIG=5 的提前老化策略) ------------------------------
  reg                       tbl_commit;
  reg [N_CLI*PW-1:0]        tbl_prio;
  wire [N_CLI*PW-1:0]       tbl_out;

  reg [N_CLI-1:0]           ev;
  reg [ID_W-1:0]            eid [0:N_CLI-1];
  wire [N_CLI*ID_W-1:0]     enq_id = {eid[3], eid[2], eid[1], eid[0]};
  wire [N_CLI-1:0]          enq_ready;

  reg                       cancel_valid;
  reg [1:0]                 cancel_client;
  reg [ID_W-1:0]           cancel_id;
  wire                      cancel_ack;
  wire                      cancel_removed;
  wire                      cancel_will_remove;

  reg                       grant_ready;
  wire                      grant_valid;
  wire [1:0]                grant_client;
  wire [ID_W-1:0]           grant_id;
  wire [PW-1:0]             grant_prio;

  wire [N_CLI-1:0]          head_vld;
  wire [N_CLI-1:0]          aged;
  wire [N_CLI*PASS_W-1:0]   pass_cnt_out;
  wire [N_CLI*ID_W-1:0]     head_id_out;
  wire [N_CLI*PW-1:0]       head_prio_out;
  wire                      grant_hold_dbg;

  dma_arbiter #(
    .ID_W        (ID_W),
    .PRIO_W      (PW),
    .N_CLI       (N_CLI),
    .STARVE_LIMIT(STARVE_LIMIT),
    .AGE_TRIG    (AGE_TRIG),
    .PASS_W      (PASS_W)
  ) dut (
    .clk              (clk),
    .rst_n            (rst_n),
    .tbl_commit       (tbl_commit),
    .tbl_prio         (tbl_prio),
    .tbl_out          (tbl_out),
    .enq_valid        (ev),
    .enq_ready        (enq_ready),
    .enq_id           (enq_id),
    .cancel_valid     (cancel_valid),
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

  //--- 精确七次边界子测试 -----------------------------------------------------
  wire cap7_done;
  integer cap7_err;
  tb_cap7 u_cap7 (
    .clk   (clk),
    .rst_n (rst_n),
    .done  (cap7_done),
    .errors(cap7_err)
  );

  //--- 自检状态/参考模型 ------------------------------------------------------
  integer err_cnt;
  integer main_done;
  integer enq_total;
  integer grant_total;
  integer cancel_ok_total;

  reg [ID_W-1:0] mq_id [0:N_CLI-1][0:MAX_Q-1];  // 每路 FIFO 参考模型
  integer        mq_n [0:N_CLI-1];
  integer        mon_pass [0:N_CLI-1];           // 监视器累计: 当前队首让过次数
  reg            enq_seen [0:1023];              // {client[1:0], id[7:0]}
  reg            grant_seen [0:1023];

  reg            edge_fire_v;
  reg [1:0]      edge_fire_c;

  integer init_i, init_j;
  initial begin
    err_cnt = 0; main_done = 0;
    enq_total = 0; grant_total = 0; cancel_ok_total = 0;
    edge_fire_v = 1'b0; edge_fire_c = 2'd0;
    rst_n = 1'b0;
    tbl_commit = 1'b0; tbl_prio = 0;
    ev = 4'b0000;
    cancel_valid = 1'b0; cancel_client = 2'd0; cancel_id = 8'd0;
    grant_ready = 1'b1;
    for (init_i = 0; init_i < N_CLI; init_i = init_i + 1) begin
      mq_n[init_i] = 0;
      mon_pass[init_i] = 0;
      eid[init_i] = 8'd0;
      for (init_j = 0; init_j < MAX_Q; init_j = init_j + 1)
        mq_id[init_i][init_j] = 8'd0;
    end
    for (init_i = 0; init_i < 1024; init_i = init_i + 1) begin
      enq_seen[init_i] = 1'b0;
      grant_seen[init_i] = 1'b0;
    end
    // 复位
    repeat (5) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    $display("[TB] reset released at beat=%0d", beat);
  end

  // VCD 波形(仅输出, 不作输入)
  initial begin
    $dumpfile("sim/dma_wave.vcd");
    $dumpvars(0, tb_dma_arbiter);
  end

  // 看门狗
  initial begin
    #2_000_000;
    $display("[TB] WATCHDOG timeout: main_done=%0d cap7_done=%0d err=%0d cap7_err=%0d",
             main_done, cap7_done, err_cnt, cap7_err);
    $display("===== TEST FAILED (watchdog) =====");
    $finish;
  end

  task automatic err_msg;
    input [8*96-1:0] m;
    begin
      err_cnt = err_cnt + 1;
      $display("[ERROR t=%0t beat=%0d] %0s", $time, beat, m);
    end
  endtask

  //--- 参考模型维护(仅监视器调用) --------------------------------------------
  task automatic model_add;
    input integer c;
    input [ID_W-1:0] id;
    integer idx;
    begin
      if (mq_n[c] >= MAX_Q) begin
        err_msg("reference queue overflow");
      end else begin
        mq_id[c][mq_n[c]] = id;
        mq_n[c] = mq_n[c] + 1;
        idx = c*256 + id[7:0];
        enq_seen[idx] = 1'b1;
        enq_total = enq_total + 1;
      end
    end
  endtask

  // 按 ID 从参考队列删除; 返回是否删掉了队首(通过 removed_head)
  task automatic model_remove;
    input  integer c;
    input  [ID_W-1:0] id;
    output integer removed_head;
    integer k, found;
    begin
      removed_head = 0; found = 0;
      for (k = 0; k < mq_n[c]; k = k + 1) begin
        if (!found && mq_id[c][k] === id) begin
          found = 1;
          if (k == 0) removed_head = 1;
        end
        if (found && k + 1 < mq_n[c])
          mq_id[c][k] = mq_id[c][k+1];
      end
      if (found) mq_n[c] = mq_n[c] - 1;
      else err_msg("cancel id not found in reference model");
    end
  endtask

  //--- 仲裁规则独立复算(读 DUT 状态输出) -------------------------------------
  // 注意: pass_cnt_out / head_prio_out 是无符号打包向量, 不能与 -1 的
  // integer 直接比较(无符号化后 -1 变成大正数, 老化最大选择会失效)。
  task automatic check_rule;
    input integer win;
    integer i, c, expc;
    reg [1:0]       base;
    reg [PASS_W-1:0] bestpc;
    reg [PW-1:0]     bestp;
    integer         have_aged, have_prio;
    begin
      base = dut.rr_ptr;
      expc = -1;
      bestpc = {PASS_W{1'b0}};
      have_aged = 0;
      // 老化队首: 计数最大, 同计数按轮转扫描顺序(严格大于才替换 => 保留
      // 扫描顺序中最先达到最大值者, 与 RTL always @* 完全一致)
      for (i = 0; i < N_CLI; i = i + 1) begin
        c = (base + i[1:0] + 2'd1) & 2'h3;
        if (head_vld[c] && (pass_cnt_out[c*PASS_W +: PASS_W] >= AGE_TRIG)) begin
          if (!have_aged ||
              (pass_cnt_out[c*PASS_W +: PASS_W] > bestpc)) begin
            have_aged = 1;
            bestpc    = pass_cnt_out[c*PASS_W +: PASS_W];
            expc      = c;
          end
        end
      end
      // 普通: 最高快照优先级, 同优先级按轮转扫描
      if (!have_aged) begin
        have_prio = 0;
        bestp     = {PW{1'b0}};
        for (c = 0; c < N_CLI; c = c + 1) begin
          if (head_vld[c] &&
              (!have_prio ||
               (head_prio_out[c*PW +: PW] > bestp))) begin
            have_prio = 1;
            bestp     = head_prio_out[c*PW +: PW];
          end
        end
        for (i = 0; i < N_CLI; i = i + 1) begin
          c = (base + i[1:0] + 2'd1) & 2'h3;
          if (expc < 0 && head_vld[c] &&
              (head_prio_out[c*PW +: PW] == bestp))
            expc = c;
        end
      end
      if (expc != win) begin
        $display("[RULE] expected winner c=%0d but grant c=%0d (rr=%0d pc=%0d,%0d,%0d,%0d prio=%0d,%0d,%0d,%0d)",
                 expc, win, base,
                 pass_cnt_out[0*8+:8], pass_cnt_out[1*8+:8],
                 pass_cnt_out[2*8+:8], pass_cnt_out[3*8+:8],
                 head_prio_out[0*2+:2], head_prio_out[1*2+:2],
                 head_prio_out[2*2+:2], head_prio_out[3*2+:2]);
        err_msg("arbitration rule mismatch");
      end
    end
  endtask

  //--- 握手监视器(在时钟有效沿 active 区采样, 与 DUT 同拍可见值一致) --------
  integer mon_c2, mon_k, mon_idx, mon_rm_head;
  reg [3:0] cancel_head_now;   // 本沿被成功撤销队首的客户端(与 DUT 清零优先对应)
  always @(posedge clk) begin
    if (rst_n) begin
      cancel_head_now = 4'b0000;

      // (a) 撤销命令本拍判定(先于入队/授权记账; 与 DUT 同沿生效)
      if (cancel_valid) begin
        if (cancel_will_remove) begin
          cancel_ok_total = cancel_ok_total + 1;
          model_remove(cancel_client, cancel_id, mon_rm_head);
          if (mon_rm_head) begin
            // DUT 中"撤销队首"分支优先于本拍的让过计数自增
            mon_pass[cancel_client] = 0;
            cancel_head_now[cancel_client] = 1'b1;
          end
        end
      end

      // (b) 入队握手 -> 参考 FIFO 追加。
      //     注意: 同沿入队的新请求在 NBA 后才成为队首, 本拍仲裁/计数使用的
      //     仍是旧队首集合, 所以下面的让过计数一律以 DUT 的 head_vld(旧状态)
      //     为准, 不能用追加后的 mq_n。
      for (mon_c2 = 0; mon_c2 < N_CLI; mon_c2 = mon_c2 + 1) begin
        if (ev[mon_c2] && enq_ready[mon_c2])
          model_add(mon_c2, enq_id[mon_c2*ID_W +: ID_W]);
      end

      // (c) 授权握手
      edge_fire_v = 1'b0;
      if (grant_valid && grant_ready) begin
        integer gc, gidv, idx;
        gc = grant_client;
        gidv = grant_id;
        grant_total = grant_total + 1;
        edge_fire_v = 1'b1;
        edge_fire_c = grant_client;

        // 全局逐项回执日志(供分阶段顺序核对)
        grant_log_c[grant_log_n]  = grant_client;
        grant_log_id[grant_log_n] = grant_id;
        grant_log_n = grant_log_n + 1;
        last_grant_c    = grant_client;
        last_grant_id   = grant_id;
        last_grant_prio = grant_prio;
        if (!grant_hold_dbg &&
            (pass_cnt_out[gc*PASS_W +: PASS_W] >= AGE_TRIG))
          aged_wins = aged_wins + 1;

        idx = gc*256 + gidv[7:0];
        if (!enq_seen[idx])
          err_msg("grant for request that was never enqueued");
        if (grant_seen[idx])
          err_msg("same request granted more than once");
        grant_seen[idx] = 1'b1;

        // FIFO 逐项顺序核对
        if (mq_n[gc] == 0 || mq_id[gc][0] !== gidv[ID_W-1:0]) begin
          $display("[MODEL] c=%0d head=%0d grant=%0d n=%0d",
                   gc, (mq_n[gc]>0 ? mq_id[gc][0] : 8'hxx), gidv, mq_n[gc]);
          err_msg("grant order violates per-client FIFO");
        end else begin
          for (mon_k = 0; mon_k < mq_n[gc]-1; mon_k = mon_k + 1)
            mq_id[gc][mon_k] = mq_id[gc][mon_k+1];
          mq_n[gc] = mq_n[gc] - 1;
        end

        // 直接授权周期(非保持完成)复算仲裁规则
        if (!grant_hold_dbg)
          check_rule(gc);

        // 从握手累计每个"旧队首"让过的成功授权。
        // 严格镜像 DUT 时序块的优先级: 本客户端被授权消费 -> 清零(上面已做);
        // 本沿队首被撤销 -> 清零且不增; 否则仅当旧状态 head_vld[k]=1 时 +1。
        serv_pass[gc] = mon_pass[gc];   // 该队首被服务前累计的让过次数
        mon_pass[gc] = 0;
        for (mon_c2 = 0; mon_c2 < N_CLI; mon_c2 = mon_c2 + 1) begin
          if (mon_c2 != gc) begin
            if (cancel_head_now[mon_c2]) begin
              mon_pass[mon_c2] = 0;
            end else if (head_vld[mon_c2]) begin
              mon_pass[mon_c2] = mon_pass[mon_c2] + 1;
              if (mon_pass[mon_c2] > STARVE_LIMIT) begin
                $display("[CAP] c=%0d head id=%0d has been bypassed %0d times",
                         mon_c2, head_id_out[mon_c2*ID_W +: ID_W],
                         mon_pass[mon_c2]);
                err_msg("wait cap 7 exceeded");
              end
            end
          end
        end

        $display("[RECEIPT t=%0t beat=%0d] GRANT c=%0d id=%3d prio=%d | pass[%0d,%0d,%0d,%0d]",
                 $time, beat, gc, gidv, grant_prio,
                 mon_pass[0], mon_pass[1], mon_pass[2], mon_pass[3]);
      end
    end
  end

  // 时钟沿后 settling 检查: DUT 计数 == 监视器计数, 且硬件计数不越界;
  // 轮转指针跟随最近完成授权的客户端。
  integer chk_c;
  integer dut_pc;
  always @(posedge clk) #2 begin
    if (rst_n) begin
      for (chk_c = 0; chk_c < N_CLI; chk_c = chk_c + 1) begin
        dut_pc = pass_cnt_out[chk_c*PASS_W +: PASS_W];
        if (dut_pc !== mon_pass[chk_c]) begin
          $display("[CNT] c=%0d dut=%0d monitor=%0d", chk_c,
                   dut_pc, mon_pass[chk_c]);
          err_msg("pass counter mismatch");
        end
        if (dut_pc > STARVE_LIMIT)
          err_msg("DUT pass counter exceeded 7");
      end
      if (edge_fire_v && dut.rr_ptr !== edge_fire_c)
        err_msg("round-robin pointer did not follow granted client");
      edge_fire_v = 1'b0;
    end
  end

  //--- 激励侧共享记录 ---------------------------------------------------------
  integer grant_log_n;
  reg [1:0]       grant_log_c   [0:511];
  reg [ID_W-1:0]  grant_log_id  [0:511];
  integer         serv_pass     [0:3];   // 每个客户端最近队首被服务时的让过计数
  integer         aged_wins;             // 走老化优先的直接授权次数
  reg [1:0]       last_grant_c;
  reg [ID_W-1:0]  last_grant_id;
  reg [PW-1:0]    last_grant_prio;
  integer         idcnt [0:3];           // 每路本地单调请求号计数器

  // 指定拍偏移(相对各阶段标记 beat)
  localparam integer OFF_TBL  = 8;
  localparam integer OFF_CCL  = 14;
  localparam integer OFF_REL  = 22;
  localparam integer OFF_D1   = 2;
  localparam integer OFF_D2   = 4;   // bD 时刻 8 项积压正以每拍 1 项消耗,
                                     // +4 拍时仍有"当前胜者之外"的队首可撤

  // 等待到第 b 个下降沿之后(带 #1 避开 beat 计数器更新竞争)
  task automatic wait_beat;
    input integer b;
    begin
      while (beat < b) begin @(negedge clk); #1; end
    end
  endtask

  task automatic wait_grant_count;
    input integer n;
    input integer to_cycles;
    integer to;
    begin
      to = 0;
      while (grant_total < n && to < to_cycles) begin
        @(posedge clk); #1; to = to + 1;
      end
      if (grant_total < n)
        err_msg("wait_grant_count timeout");
    end
  endtask

  task automatic wait_drain;
    integer to;
    begin
      to = 0;
      while ((head_vld !== 4'b0000 || grant_hold_dbg !== 1'b0) && to < 4000) begin
        @(posedge clk); #1; to = to + 1;
      end
      if (head_vld !== 4'b0000 || grant_hold_dbg !== 1'b0)
        err_msg("drain timeout");
      repeat (2) @(posedge clk);
    end
  endtask

  task automatic wait_hold_state;
    input integer v;
    integer to;
    begin
      to = 0;
      while (grant_hold_dbg !== v[0] && to < 200) begin
        @(posedge clk); #1; to = to + 1;
      end
      if (grant_hold_dbg !== v[0]) err_msg("grant hold state timeout");
    end
  endtask

  function [N_CLI*PW-1:0] pack_tbl;
    input [PW-1:0] p0;
    input [PW-1:0] p1;
    input [PW-1:0] p2;
    input [PW-1:0] p3;
    begin
      pack_tbl = {p3, p2, p1, p0};
    end
  endfunction

  // 整版提交优先级表(单拍 tbl_commit)
  task automatic commit_tbl;
    input [N_CLI*PW-1:0] t;
    begin
      @(negedge clk);
      tbl_prio   = t;
      tbl_commit = 1'b1;
      @(negedge clk);
      tbl_commit = 1'b0;
    end
  endtask

  // 单路入队一次(请求号由调用方给本地单调值)
  task automatic send_enq;
    input integer        c;
    input [ID_W-1:0]    id;
    begin
      @(negedge clk);
      ev[c]   = 1'b1;
      eid[c]  = id;
      @(posedge clk);
      while (!(ev[c] && enq_ready[c])) @(posedge clk);
      @(negedge clk);
      ev[c] = 1'b0;
    end
  endtask

  // 计数器驱动的连续竞争流量
  task automatic gen_client;
    input integer c;
    input integer n;
    integer i;
    begin
      for (i = 0; i < n; i = i + 1) begin
        send_enq(c, idcnt[c][ID_W-1:0]);
        idcnt[c] = idcnt[c] + 1;
      end
    end
  endtask

  // 高速连续流量: valid 全程保持, 每个下降沿更新为下一个本地单调号;
  // DUT 在随后的上升沿只要可接收(次槽空)就按该号入队。深度2 + 每拍授权
  // 消费会持续腾出槽位, 因此能保证该客户端在每个仲裁拍都有队首(制造持续
  // 高优先级竞争, 而不会像逐笔 send_enq 那样出现节拍空隙)。
  // cycles = 保持驱动的下降沿节拍数(其中未被握手接受的号自动跳过)。
  task automatic flood_hold;
    input integer c;
    input integer cycles;
    integer k;
    begin
      @(negedge clk);
      ev[c] = 1'b1;
      for (k = 0; k < cycles; k = k + 1) begin
        eid[c] = idcnt[c][ID_W-1:0];
        idcnt[c] = idcnt[c] + 1;
        @(negedge clk);   // 本号跨过随后的 posedge 被 DUT 采样
      end
      ev[c] = 1'b0;
    end
  endtask

  // 三路低优先级请求在同一个下降沿同时到达
  task automatic burst_lows;
    input [ID_W-1:0] id1;
    input [ID_W-1:0] id2;
    input [ID_W-1:0] id3;
    begin
      repeat (4) @(negedge clk);
      ev[1] = 1'b1; ev[2] = 1'b1; ev[3] = 1'b1;
      eid[1] = id1; eid[2] = id2; eid[3] = id3;
      @(posedge clk);
      while (!(ev[1] && enq_ready[1] && ev[2] && enq_ready[2] &&
               ev[3] && enq_ready[3])) @(posedge clk);
      @(negedge clk);
      ev[1] = 1'b0; ev[2] = 1'b0; ev[3] = 1'b0;
    end
  endtask

  // 四路各填 2 槽(两轮同发), 制造 8 项待发积压
  task automatic fill_all_two;
    integer r, c;
    begin
      for (r = 0; r < 2; r = r + 1) begin
        @(negedge clk);
        for (c = 0; c < N_CLI; c = c + 1) begin
          ev[c]  = 1'b1;
          eid[c] = idcnt[c][ID_W-1:0];
        end
        @(posedge clk);
        while (!(ev[0] && enq_ready[0] && ev[1] && enq_ready[1] &&
                 ev[2] && enq_ready[2] && ev[3] && enq_ready[3])) @(posedge clk);
        @(negedge clk);
        for (c = 0; c < N_CLI; c = c + 1) begin
          ev[c] = 1'b0;
          idcnt[c] = idcnt[c] + 1;
        end
      end
    end
  endtask

  // 在指定绝对节拍 B 发起撤销并等待寄存应答。
  // exp_c>=0 时要求当时授权目标恰好为 (exp_c,exp_id); exp_c<0 时动态 targeting
  // 当前仲裁出的授权(用于"撤销撞上授权")。返回 cancel_removed。
  task automatic cancel_at_beat;
    input integer        B;
    input integer        exp_c;
    input [ID_W-1:0]     exp_id;
    output integer       got_rm;
    integer to;
    begin
      wait_beat(B);
      if (grant_valid !== 1'b1)
        err_msg("cancel_at_beat: no grant presented at scheduled beat");
      if (exp_c >= 0 &&
          (grant_client != exp_c || grant_id !== exp_id)) begin
        $display("[CANCEL] scheduled target c=%0d id=%0d but grant c=%0d id=%0d beat=%0d",
                 exp_c, exp_id, grant_client, grant_id, beat);
        err_msg("cancel collision target mismatch");
      end
      cancel_valid   = 1'b1;
      cancel_client  = grant_client;
      cancel_id      = grant_id;
      to = 0;
      begin : wait_ack
        while (cancel_ack !== 1'b1 && to < 30) begin
          @(posedge clk); #1; to = to + 1;
        end
      end
      if (cancel_ack !== 1'b1) err_msg("cancel_ack timeout");
      got_rm = cancel_removed;
      @(negedge clk);
      cancel_valid = 1'b0;
    end
  endtask

  // 在指定节拍撤销"当前授权目标之外的另一个队首"(应成功, 且与他人授权同拍)
  task automatic cancel_other_at_beat;
    input  integer B;
    output integer got_rm;
    integer c, to, tgt;
    begin
      wait_beat(B);
      if (grant_valid !== 1'b1) err_msg("cancel_other: no grant at beat");
      tgt = -1;
      for (c = 0; c < N_CLI; c = c + 1) begin
        if (tgt < 0 && head_vld[c] && (c != grant_client)) tgt = c;
      end
      if (tgt < 0) begin
        err_msg("cancel_other: no non-winning head available");
        got_rm = -1;
      end else begin
        cancel_valid  = 1'b1;
        cancel_client = tgt[1:0];
        cancel_id     = head_id_out[tgt*ID_W +: ID_W];
        to = 0;
        while (cancel_ack !== 1'b1 && to < 30) begin
          @(posedge clk); #1; to = to + 1;
        end
        if (cancel_ack !== 1'b1) err_msg("cancel_other ack timeout");
        got_rm = cancel_removed;
        @(negedge clk);
        cancel_valid = 1'b0;
        $display("[CANCEL] beat=%0d removed non-winning head c=%0d id=%03d -> removed=%0d",
                 beat, tgt, cancel_id, got_rm);
      end
    end
  endtask

  //--- 主激励序列: A 持续竞争 / B 低优先级同时到达 / C 背压换表+撤销 / D 撞授权
  initial begin : stim_main
    integer i, cD, bA_enq0, bA_grant0, bB_aged0, bB_log0;
    integer bC_g0, bD, bC, rmC, rmD1, rmD2, bB_to;
    reg [ID_W-1:0] bid1, bid2, bid3, cid;

    grant_log_n = 0;
    aged_wins   = 0;
    for (i = 0; i < N_CLI; i = i + 1) begin
      idcnt[i]    = 1;
      serv_pass[i] = 0;
    end
    last_grant_c = 2'd0; last_grant_id = 8'd0; last_grant_prio = 2'd0;

    wait (rst_n === 1'b1);
    repeat (2) @(posedge clk);

    //======================== 阶段 A: 持续竞争 ================================
    $display("\n[PHASE A] sustained contention begin beat=%0d", beat);
    commit_tbl(pack_tbl(2'd2, 2'd0, 2'd3, 2'd1)); // c2 最高, c1 最低
    bA_enq0   = enq_total;
    bA_grant0 = grant_total;
    fork
      gen_client(0, 16);
      gen_client(1, 16);
      gen_client(2, 16);
      gen_client(3, 16);
    join
    wait_drain();
    $display("[PHASE A] done: enq=%0d grant=%0d aged_grants=%0d beat=%0d",
             enq_total-bA_enq0, grant_total-bA_grant0, aged_wins, beat);
    if (enq_total - bA_enq0 != 64) err_msg("Phase A: expected 64 enqueues");
    if (grant_total - bA_grant0 != 64) err_msg("Phase A: expected 64 grants/receipts");
    if (aged_wins == 0) err_msg("Phase A: aging/starvation path never exercised");

    //================= 阶段 B: 多个低优先级请求同时到达 ======================
    wait_drain();
    commit_tbl(pack_tbl(2'd3, 2'd0, 2'd0, 2'd0)); // c0 高; c1/c2/c3 低
    bB_aged0 = aged_wins;
    bB_log0  = grant_log_n;
    bid1 = idcnt[1][ID_W-1:0]; bid2 = idcnt[2][ID_W-1:0]; bid3 = idcnt[3][ID_W-1:0];
    $display("\n[PHASE B] simultaneous low arrivals ids c1=%0d c2=%0d c3=%0d begin beat=%0d",
             bid1, bid2, bid3, beat);
    fork
      // 高优先级 c0: 保持 valid 的连续计数器流量, 确保低优先级队首等待期间
      // 每个仲裁拍都有高优先级队首可赢(否则同步低请求会因流量空隙被提前轮转)
      begin
        flood_hold(0, 70);
      end
      begin
        // 先等高优先级流量真正建立(队首可见并稳定几拍)
        bB_to = 0;
        while (head_vld[0] !== 1'b1 && bB_to < 200) begin
          @(posedge clk); #1; bB_to = bB_to + 1;
        end
        repeat (4) @(posedge clk);
        // 三路低优先级请求在同一个下降沿同时到达
        burst_lows(bid1, bid2, bid3);
        idcnt[1] = idcnt[1] + 1;
        idcnt[2] = idcnt[2] + 1;
        idcnt[3] = idcnt[3] + 1;
        // 等待三个同步低请求全部获得逐项回执
        bB_to = 0;
        while ((grant_seen[1*256 + bid1] !== 1'b1 ||
                grant_seen[2*256 + bid2] !== 1'b1 ||
                grant_seen[3*256 + bid3] !== 1'b1) && bB_to < 500) begin
          @(posedge clk); #1; bB_to = bB_to + 1;
        end
        if (bB_to >= 500) err_msg("Phase B: synchronized low receipt timeout");
      end
    join
    wait_drain();
    $display("[PHASE B] done: log entries %0d..%0d; served pass counts c1/c2/c3 = %0d/%0d/%0d; new aged grants=%0d beat=%0d",
             bB_log0, grant_log_n-1, serv_pass[1], serv_pass[2], serv_pass[3],
             aged_wins-bB_aged0, beat);
    // 三个同步低队首同时达到老化点后, 应按 max-count+轮转 被提前服务,
    // 兑现的让过次数落在 [AGE_TRIG, STARVE_LIMIT] 内, 且队列级联应触到 7。
    if (aged_wins - bB_aged0 < 3) err_msg("Phase B: aging path did not serve all 3 synchronized lows");
    if (grant_seen[1*256 + bid1] !== 1'b1) err_msg("Phase B: low c1 id not receipted");
    if (grant_seen[2*256 + bid2] !== 1'b1) err_msg("Phase B: low c2 id not receipted");
    if (grant_seen[3*256 + bid3] !== 1'b1) err_msg("Phase B: low c3 id not receipted");
    if (serv_pass[1] < AGE_TRIG || serv_pass[2] < AGE_TRIG ||
        serv_pass[3] < AGE_TRIG)
      err_msg("Phase B: synchronized lows not served via early-aging (pass below AGE_TRIG)");
    if (serv_pass[1] > STARVE_LIMIT || serv_pass[2] > STARVE_LIMIT ||
        serv_pass[3] > STARVE_LIMIT)
      err_msg("Phase B: a synchronized low exceeded the 7-bypass cap");
    // 同步队列在 max-count 排空下应形成 5/6/7 级联: 至少一个队首恰好在
    // 第 7 次让过后被服务(上限边界被真实触到), 且不会有两个队首同时卡在 7。
    if (serv_pass[1] < STARVE_LIMIT && serv_pass[2] < STARVE_LIMIT &&
        serv_pass[3] < STARVE_LIMIT)
      err_msg("Phase B: cap-7 boundary never reached by synchronized lows");
    if ((serv_pass[1] >= STARVE_LIMIT) + (serv_pass[2] >= STARVE_LIMIT) +
        (serv_pass[3] >= STARVE_LIMIT) > 1)
      err_msg("Phase B: more than one synchronized low serviced at the cap boundary");

    //========= 阶段 C: 背压期间整版换表 + 撤销撞上保持中的授权 ================
    wait_drain();
    commit_tbl(pack_tbl(2'd1, 2'd1, 2'd2, 2'd1)); // 旧表: c2=2
    bC_g0 = grant_total;
    @(negedge clk);
    grant_ready = 1'b0;                            // 下游停收
    cid = idcnt[2][ID_W-1:0];
    idcnt[2] = idcnt[2] + 1;
    send_enq(2, cid);                              // 入队时快照 prio=2
    wait_hold_state(1);
    #2;
    if (grant_client !== 2 || grant_id !== cid || grant_prio !== 2'd2)
      err_msg("Phase C: issued grant payload mismatch");
    bC = beat;
    $display("\n[PHASE C] grant held at beat=%0d c=2 id=%0d prio=%d; scheduled table@+%0d cancel@+%0d release@+%0d",
             bC, cid, grant_prio, OFF_TBL, OFF_CCL, OFF_REL);

    // 指定拍: 整版切换优先级表(c2 新表项=0); 已保持授权必须仍是旧快照 prio=2
    wait_beat(bC + OFF_TBL);
    tbl_prio   = pack_tbl(2'd3, 2'd3, 2'd0, 2'd3);
    tbl_commit = 1'b1;
    @(negedge clk);
    tbl_commit = 1'b0;
    #1;
    if (tbl_out !== pack_tbl(2'd3, 2'd3, 2'd0, 2'd3))
      err_msg("Phase C: new priority table not visible on tbl_out");
    if (grant_client !== 2 || grant_id !== cid || grant_prio !== 2'd2)
      err_msg("Phase C: held grant payload changed after whole-table switch");
    $display("[PHASE C] table switched at beat=%0d; held grant still uses receive-time prio=2",
             beat);

    // 指定拍: 撤销撞上"保持中"的授权 -> 必须失败
    cancel_at_beat(bC + OFF_CCL, 2, cid, rmC);
    if (rmC !== 0) err_msg("Phase C: cancel of a held grant must be rejected");
    if (grant_client !== 2 || grant_id !== cid || grant_prio !== 2'd2)
      err_msg("Phase C: held grant payload changed after cancel collision");
    $display("[PHASE C] cancel collided with held grant at beat~%0d -> removed=%0d (expected 0)",
             beat, rmC);

    // 指定拍: 下游恢复接收, 同一次授权完成且只完成一次
    wait_beat(bC + OFF_REL);
    grant_ready = 1'b1;
    wait_grant_count(bC_g0 + 1, 300);
    repeat (2) @(posedge clk);
    if (last_grant_c !== 2 || last_grant_id !== cid || last_grant_prio !== 2'd2)
      err_msg("Phase C: completion receipt wrong client/id/priority snapshot");
    if (grant_seen[2*256 + cid] !== 1'b1)
      err_msg("Phase C: held request not receipted exactly once");
    wait_drain();
    grant_ready = 1'b1;

    //========= 阶段 D: 撤销撞上当拍授权(ready=1) + 同拍撤销另一队首 ==========
    wait_drain();
    commit_tbl(pack_tbl(2'd1, 2'd1, 2'd1, 2'd1)); // 同级 -> 纯轮转
    fill_all_two();                               // 四路各 2 槽, 8 项积压
    #1;                                           // 等下降沿 beat 计数器更新完
    bD = beat;
    $display("\n[PHASE D] cancel/grant collisions at designated beats bD+%0d / bD+%0d (bD=%0d)",
             OFF_D1, OFF_D2, bD);

    // D1: 指定拍撤销"本拍正在发出的授权"的目标 -> 授权优先, 撤销失败
    cancel_at_beat(bD + OFF_D1, -1, 8'd0, rmD1);
    if (rmD1 !== 0) err_msg("Phase D: cancel colliding with issued grant must fail");
    $display("[PHASE D] winner-collision cancel serviced at beat~%0d, removed=%0d", beat, rmD1);

    // D2: 指定拍撤销同拍授权之外的另一个等待队首 -> 撤销成功
    cancel_other_at_beat(bD + OFF_D2, rmD2);
    if (rmD2 !== 1) err_msg("Phase D: cancel of a non-winning waiting head must succeed");

    wait_drain();
    $display("[PHASE D] drain complete at beat=%0d", beat);

    main_done = 1'b1;
    $display("[TB] main stimulus finished at beat=%0d", beat);
  end

  //--- 汇总与结束 -------------------------------------------------------------
  initial begin : verdict
    wait (main_done === 1'b1 && cap7_done === 1'b1);
    repeat (6) @(posedge clk);
    $display("------------------------------------------------------------");
    $display("[SUMMARY] enq_handshakes=%0d grant_handshakes=%0d cancel_removed=%0d",
             enq_total, grant_total, cancel_ok_total);
    if (enq_total - cancel_ok_total != grant_total)
      err_msg("accounting mismatch: enq-cancel != grants");
    for (init_i = 0; init_i < N_CLI; init_i = init_i + 1)
      if (mq_n[init_i] != 0)
        err_msg("reference model not drained at end");
    if (err_cnt == 0 && cap7_err == 0) begin
      $display("===== TEST PASSED: all scenarios, cap checks and receipts OK =====");
    end else begin
      $display("===== TEST FAILED: main_errors=%0d cap7_errors=%0d =====",
               err_cnt, cap7_err);
    end
    $finish;
  end

endmodule
