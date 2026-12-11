//==============================================================================
// tb_q2.v —— dma_q2 深度-2 队列的定向自检(不依赖顶层仲裁器)。
//
// 重点回归曾在整仿中暴露的 corner:
//   * "仅队首"队列在同一上升沿既要 grant_take 消费队首、又要接收新入队时,
//     新请求必须写入刚腾出的槽0, 不得丢失(旧的分分支实现会丢掉该入队项);
//   * 队首同拍被撤销 + 新入队同理;
//   * 次槽撤销、队首撤销、满队列拒绝入队、locked 队首禁止撤销、
//     两槽时 grant_take 后次槽正确上移。
// 所有检查自比对, 结束打印 ===== TB_Q2 PASSED/FAILED =====。
// 无预录波形、无厂商 IP。
//==============================================================================
`timescale 1ns/1ps

module tb_q2;

  localparam integer ID_W   = 8;
  localparam integer PRIO_W = 2;

  reg              clk;
  reg              rst_n;

  reg              enq_valid;
  wire             enq_ready;
  reg  [ID_W-1:0]  enq_id;
  reg  [PRIO_W-1:0] enq_prio;

  reg              cancel_v;
  reg  [ID_W-1:0]  cancel_id;
  wire             cancel_match;
  wire             cancel_head_rm;

  reg              head_locked;
  reg              grant_take;

  wire             head_valid;
  wire [ID_W-1:0]  head_id;
  wire [PRIO_W-1:0] head_prio;
  wire [1:0]       qcount;

  integer          errors;
  integer          checks;

  dma_q2 #(
    .ID_W   (ID_W),
    .PRIO_W (PRIO_W)
  ) u_q (
    .clk            (clk),
    .rst_n          (rst_n),
    .enq_valid      (enq_valid),
    .enq_ready      (enq_ready),
    .enq_id         (enq_id),
    .enq_prio       (enq_prio),
    .cancel_v       (cancel_v),
    .cancel_id      (cancel_id),
    .cancel_match   (cancel_match),
    .cancel_head_rm (cancel_head_rm),
    .head_locked    (head_locked),
    .grant_take     (grant_take),
    .head_valid     (head_valid),
    .head_id        (head_id),
    .head_prio      (head_prio),
    .qcount         (qcount)
  );

  initial clk = 1'b0;
  always #5 clk = ~clk;

  initial begin
    $dumpfile("sim/tb_q2_wave.vcd");
    $dumpvars(0, tb_q2);
  end

  task automatic chk;
    input            cond;
    input [8*120-1:0] msg;
    begin
      checks = checks + 1;
      if (cond !== 1'b1) begin
        errors = errors + 1;
        $display("[TB_Q2] ERROR: %0s (head_v=%0d id=%0d pr=%0d cnt=%0d match=%0d hrm=%0d ready=%0d)",
                 msg, head_valid, head_id, head_prio, qcount,
                 cancel_match, cancel_head_rm, enq_ready);
      end
    end
  endtask

  // 在下降沿发起一次"被接受"的入队脉冲(单拍采样)
  task automatic enq_one;
    input [ID_W-1:0]   id;
    input [PRIO_W-1:0] pr;
    begin
      @(negedge clk);
      enq_valid = 1'b1;
      enq_id    = id;
      enq_prio  = pr;
      @(posedge clk); #2;
      enq_valid = 1'b0;
    end
  endtask

  initial begin : q2_main
    errors = 0; checks = 0;
    rst_n       = 1'b0;
    enq_valid   = 1'b0; enq_id = 8'd0; enq_prio = 2'd0;
    cancel_v    = 1'b0; cancel_id = 8'd0;
    head_locked = 1'b0; grant_take = 1'b0;

    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;
    @(posedge clk); #2;
    chk(head_valid === 1'b0 && qcount === 2'd0, "reset leaves queue empty");
    chk(enq_ready === 1'b1, "empty queue accepts enqueue");

    //--- 基本入队顺序与快照优先级 -------------------------------------------
    enq_one(8'd11, 2'd1);
    chk(head_valid === 1'b1 && head_id === 8'd11 && head_prio === 2'd1 &&
        qcount === 2'd1, "first enqueue becomes head id=11 pr=1");
    chk(enq_ready === 1'b1, "head-only queue still has slot1 ready");

    enq_one(8'd22, 2'd2);
    chk(head_id === 8'd11 && head_prio === 2'd1 && qcount === 2'd2,
        "second enqueue fills slot1, head stays id=11");
    chk(enq_ready === 1'b0, "full depth-2 queue rejects enqueue");

    //--- 满队列时入队被忽略 --------------------------------------------------
    @(negedge clk);
    enq_valid = 1'b1; enq_id = 8'd33; enq_prio = 2'd3;
    #1;
    chk(enq_ready === 1'b0, "ready low while full");
    @(posedge clk); #2;
    chk(qcount === 2'd2 && head_id === 8'd11, "rejected enqueue does not change queue");
    enq_valid = 1'b0;

    //--- 撤销次槽 id=22(队首不动) -------------------------------------------
    @(negedge clk);
    cancel_v = 1'b1; cancel_id = 8'd22;
    #1;
    chk(cancel_match === 1'b1 && cancel_head_rm === 1'b0,
        "cancel of slot1 matches but is not head removal");
    @(posedge clk); #2;
    chk(qcount === 2'd1 && head_id === 8'd11 && head_prio === 2'd1,
        "slot1 cancel removes id=22, head id=11 remains");
    @(negedge clk);
    cancel_v = 1'b0;

    //--- 重新填次槽, 再撤队首 ------------------------------------------------
    enq_one(8'd22, 2'd2);
    chk(qcount === 2'd2 && head_id === 8'd11, "refill slot1 id=22");

    @(negedge clk);
    cancel_v = 1'b1; cancel_id = 8'd11;
    #1;
    chk(cancel_match === 1'b1 && cancel_head_rm === 1'b1,
        "cancel of head id=11 asserts head removal");
    @(posedge clk); #2;
    chk(qcount === 2'd1 && head_id === 8'd22 && head_prio === 2'd2,
        "head cancel shifts slot1 id=22 into head");
    @(negedge clk);
    cancel_v = 1'b0;

    // 清掉剩余项
    @(negedge clk);
    grant_take = 1'b1;
    @(posedge clk); #2;
    grant_take = 1'b0;
    chk(head_valid === 1'b0 && qcount === 2'd0, "grant take empties queue");

    //=== 回归点 1: 同拍 grant_take(消费唯一队首) + push(新号) 不得丢项 ======
    enq_one(8'd77, 2'd3);                 // 仅队首 id=77
    @(negedge clk);
    grant_take = 1'b1;                    // 本拍消费 id=77
    enq_valid  = 1'b1;                    // 同拍新入队 id=88
    enq_id     = 8'd88;
    enq_prio   = 2'd2;
    @(posedge clk); #2;
    chk(head_valid === 1'b1 && head_id === 8'd88 && head_prio === 2'd2 &&
        qcount === 2'd1,
        "same-cycle grant-take + enqueue keeps new id=88 as head (regression)");
    grant_take = 1'b0;
    enq_valid  = 1'b0;

    // 新队首可被正常消费
    @(negedge clk);
    grant_take = 1'b1;
    @(posedge clk); #2;
    grant_take = 1'b0;
    chk(head_valid === 1'b0 && qcount === 2'd0, "id=88 consumed after collision edge");

    //=== 回归点 2: 同拍撤队首 + 入队, 新项成为队首 ---------------------------
    enq_one(8'd101, 2'd1);
    @(negedge clk);
    cancel_v   = 1'b1; cancel_id = 8'd101;
    enq_valid  = 1'b1; enq_id = 8'd102; enq_prio = 2'd3;
    #1;
    chk(cancel_head_rm === 1'b1, "head cancel+enq: head removal decision");
    @(posedge clk); #2;
    chk(head_valid === 1'b1 && head_id === 8'd102 && head_prio === 2'd3 &&
        qcount === 2'd1,
        "same-cycle head-cancel + enqueue places id=102 at head");
    cancel_v  = 1'b0;
    enq_valid = 1'b0;

    //--- locked 队首不可撤销(授权发起/保持窗口) ------------------------------
    @(negedge clk);
    head_locked = 1'b1;
    cancel_v    = 1'b1; cancel_id = 8'd102;
    #1;
    chk(cancel_match === 1'b0 && cancel_head_rm === 1'b0,
        "locked head cancel must not match/remove");
    @(posedge clk); #2;
    chk(head_id === 8'd102 && qcount === 2'd1, "locked head survives cancel");
    @(negedge clk);
    cancel_v    = 1'b0;
    head_locked = 1'b0;

    @(negedge clk);
    grant_take = 1'b1;
    @(posedge clk); #2;
    grant_take = 1'b0;
    chk(head_valid === 1'b0, "cleanup consume id=102");

    //--- 两槽时 grant_take: 次槽上移且计数正确 -------------------------------
    enq_one(8'd1, 2'd0);
    enq_one(8'd2, 2'd1);
    @(negedge clk);
    grant_take = 1'b1;
    @(posedge clk); #2;
    grant_take = 1'b0;
    chk(head_id === 8'd2 && head_prio === 2'd1 && qcount === 2'd1,
        "grant take shifts slot1 id=2 to head");
    @(negedge clk);
    grant_take = 1'b1;
    @(posedge clk); #2;
    grant_take = 1'b0;
    chk(head_valid === 1'b0 && qcount === 2'd0, "second grant take empties queue");

    //--- 汇总 ----------------------------------------------------------------
    $display("------------------------------------------------------------");
    $display("[TB_Q2] checks=%0d errors=%0d", checks, errors);
    if (errors == 0)
      $display("===== TB_Q2 PASSED: dma_q2 directed corner checks OK =====");
    else
      $display("===== TB_Q2 FAILED: %0d error(s) =====", errors);
    #20;
    $finish;
  end

  initial begin
    #5_000_000;
    $display("===== TB_Q2 FAILED (watchdog) =====");
    $finish;
  end

endmodule
