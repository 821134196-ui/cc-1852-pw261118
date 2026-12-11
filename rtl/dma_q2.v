//==============================================================================
// dma_q2.v
// 单个 DMA 客户端的深度 2 待发队列。
//   - 槽0 为队首(最旧未撤销请求), 只有队首参与顶层仲裁; 槽1 为次队。
//   - 入队握手 enq_valid & enq_ready; enq_ready = 次槽为空(最多2项)。
//   - 入队时写入的 prio 由顶层从"当前优先级表"快照得到, 之后换表不影响本项。
//   - 撤销为单拍选通 cancel_v + cancel_id(只路由到目标客户端):
//       * 可撤销任何"尚未发出授权"的项;
//       * head_locked=1 表示队首本拍正在被授权(valid 已发起)或授权保持中,
//         此时队首不可撤; 次槽从不参与授权, 任何时候都可撤。
//   - grant_take 表示共享授权通道本拍握手完成、本客户端队首被授权消费,
//     次槽上移为新队首。
//   - 纯同步时序, 所有寄存器在时钟沿更新, 组合输出无锁存器。
//==============================================================================
`timescale 1ns/1ps

module dma_q2 #(
  parameter integer ID_W   = 8,
  parameter integer PRIO_W = 2
)(
  input  wire              clk,
  input  wire              rst_n,        // 异步? 这里用同步释放风格: 低有效同步复位

  // 入队
  input  wire              enq_valid,
  output wire              enq_ready,
  input  wire [ID_W-1:0]   enq_id,
  input  wire [PRIO_W-1:0] enq_prio,     // 接收时刻优先级表项的快照

  // 撤销命令(单拍), 顶层只把目标客户端的 cancel_v 拉高
  input  wire              cancel_v,
  input  wire [ID_W-1:0]  cancel_id,
  output wire              cancel_match,      // 本拍存在"可撤销"匹配项(组合)
  output wire              cancel_head_rm,  // 本拍可撤销的是队首(组合, 供等待计数清零)

  // 授权
  input  wire              head_locked,   // 队首已是授权对象(发起/保持), 禁止撤销
  input  wire              grant_take,    // 授权握手完成, 消费队首

  // 队首状态
  output wire              head_valid,
  output wire [ID_W-1:0]   head_id,
  output wire [PRIO_W-1:0] head_prio,
  output wire [1:0]        qcount
);

  reg              v0, v1;
  reg [ID_W-1:0]   id0, id1;
  reg [PRIO_W-1:0] pr0, pr1;

  // 不变量: v1=1 时 v0 必为 1
  assign enq_ready = ~v1;
  assign qcount    = {1'b0, v0} + {1'b0, v1};

  assign head_valid = v0;
  assign head_id    = id0;
  assign head_prio  = pr0;

  //--- 撤销匹配 ---------------------------------------------------------------
  wire match0 = v0 && (id0 == cancel_id);
  wire match1 = v1 && (id1 == cancel_id);

  // 队首若正处于授权发起/保持窗口, 撤销不得移除(授权已发出)
  wire rm0 = cancel_v && match0 && !head_locked;
  wire rm1 = cancel_v && match1;

  assign cancel_match     = rm0 || rm1;
  assign cancel_head_rm   = rm0;

  //--- 入队握手 ----------------------------------------------------------------
  wire push = enq_valid && enq_ready;   // enq_ready = ~v1(旧状态次槽空)

  //--- 时序更新: 统一计算下一状态 ---------------------------------------------
  // 关键: 队首在同一沿被授权消费/撤销、且新请求同拍入队时(典型为"仅队首"
  // 队列), 新请求必须写入刚腾出的槽0, 不能被旧的分分支逻辑丢弃。
  always @(posedge clk) begin : q_seq
    reg              nv0, nv1;
    reg [ID_W-1:0]   nid0, nid1;
    reg [PRIO_W-1:0] npr0, npr1;
    reg              survive1;

    if (!rst_n) begin
      v0   <= 1'b0;
      v1   <= 1'b0;
      id0  <= {ID_W{1'b0}};
      id1  <= {ID_W{1'b0}};
      pr0  <= {PRIO_W{1'b0}};
      pr1  <= {PRIO_W{1'b0}};
    end else begin
      // 默认保持
      nv0 = v0;  nid0 = id0;  npr0 = pr0;
      nv1 = v1;  nid1 = id1;  npr1 = pr1;

      // 1) 次槽撤销(可与队首移除同拍; 两者 ID 不同, 此处统一处理)
      if (rm1) begin
        nv1   = 1'b0;
        nid1  = {ID_W{1'b0}};
        npr1  = {PRIO_W{1'b0}};
      end

      // 2) 队首被授权消费或被撤销: 存活的次槽上移为新队首, 原槽1腾空
      if (grant_take || rm0) begin
        survive1 = v1 && !rm1;
        nv0  = survive1;
        nid0 = survive1 ? id1 : {ID_W{1'b0}};
        npr0 = survive1 ? pr1 : {PRIO_W{1'b0}};
        nv1  = 1'b0;
        nid1 = {ID_W{1'b0}};
        npr1 = {PRIO_W{1'b0}};
      end

      // 3) 入队: 槽0空(空队列或队首刚被移除)就写槽0, 否则写槽1。
      //    push 以旧状态 enq_ready=~v1 为前提, 即旧槽1必空; 步骤2又会
      //    腾空槽1, 因此目标槽一定空闲。
      if (push) begin
        if (!nv0) begin
          nv0  = 1'b1;
          nid0 = enq_id;
          npr0 = enq_prio;
        end else begin
          nv1  = 1'b1;
          nid1 = enq_id;
          npr1 = enq_prio;
        end
      end

      v0   <= nv0;   v1   <= nv1;
      id0  <= nid0;  id1  <= nid1;
      pr0  <= npr0;  pr1  <= npr1;
    end
  end

endmodule
