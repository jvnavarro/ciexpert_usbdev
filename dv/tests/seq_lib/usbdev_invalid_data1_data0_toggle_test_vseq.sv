// Verify detection and reporting of unexpected OUT Data Toggle bits (DATA0/DATA1):
//   - Phase 1: Initial unexpected DATA1 when expecting DATA0 -> ACK + link_out_err
//   - Phase 2: Valid DATA0 followed by 2 consecutive duplicate DATA0 packets (no toggle)
//              -> each duplicate gets ACK + link_out_err, dropped without flipping toggle
//   - Phase 3: Valid DATA1 followed by 2 consecutive duplicate DATA1 packets (no toggle)
//              -> each duplicate gets ACK + link_out_err, dropped without flipping toggle
//   - Phase 4: Multi-endpoint isolation (ep_b unaffected) + clean recovery on ep_a
class usbdev_invalid_data1_data0_toggle_test_vseq extends usbdev_base_vseq;
    `uvm_object_utils(usbdev_invalid_data1_data0_toggle_test_vseq)

    localparam bit [6:0] DEV_ADDR = 7'h12;

    rand bit [3:0] ep_a, ep_b;
    rand bit [4:0] out_buf_a, out_buf_b;

    constraint eps_c {
        ep_a inside {[0:11]};
        ep_b inside {[0:11]};
        ep_a != ep_b;
    }
    constraint bufs_c { out_buf_a != out_buf_b; }

    function new(string name = "usbdev_invalid_data1_data0_toggle_test_vseq");
        super.new(name);
    endfunction

    // Check both intr_state[IntrLinkOutErr] and the physical intr_link_out_err_o pin.
    virtual task check_link_out_err(bit exp_val, string ctx);
        uvm_reg_data_t intr_val;
        csr_rd(.ptr(ral.intr_state), .value(intr_val));
        `DV_CHECK_EQ(intr_val[IntrLinkOutErr], exp_val,
                     $sformatf("[%s] intr_state[IntrLinkOutErr] mismatch", ctx))
        `DV_CHECK_EQ(cfg.intr_vif.pins[IntrLinkOutErr], exp_val,
                     $sformatf("[%s] intr_vif.pins[IntrLinkOutErr] mismatch", ctx))
    endtask : check_link_out_err

    // Write-1-to-clear IntrLinkOutErr and verify both register and pin return to 0.
    virtual task clear_and_check_link_out_err(string ctx);
        csr_wr(.ptr(ral.intr_state), .value(32'h1 << IntrLinkOutErr));
        cfg.clk_rst_vif.wait_clks(2);
        check_link_out_err(1'b0, {ctx, "_Cleared"});
    endtask : clear_and_check_link_out_err

    // Verify invariants after a bad-toggle packet is ACKed and discarded:
    //   1. RX FIFO remains empty and pkt_received did not assert
    //   2. av_out_depth was NOT consumed
    //   3. Neither ep_a nor ep_b out_data_toggle changed
    virtual task check_toggle_drop_invariants(bit          exp_tog_a,
                                              bit          exp_tog_b,
                                              int unsigned exp_av_depth,
                                              string       ctx);
        uvm_reg_data_t stat_val, intr_val, tog_val;

        csr_rd(.ptr(ral.usbstat),         .value(stat_val));
        csr_rd(.ptr(ral.intr_state),      .value(intr_val));
        csr_rd(.ptr(ral.out_data_toggle), .value(tog_val));

        `DV_CHECK_EQ(get_field_val(ral.usbstat.rx_empty, stat_val), 1'b1,
                     $sformatf("[%s] usbstat.rx_empty should remain 1", ctx))
        `DV_CHECK_EQ(intr_val[IntrPktReceived], 1'b0,
                     $sformatf("[%s] pkt_received should remain 0", ctx))
        `DV_CHECK_EQ(get_field_val(ral.usbstat.av_out_depth, stat_val), exp_av_depth,
                     $sformatf("[%s] av_out_depth should remain %0d", ctx, exp_av_depth))
        `DV_CHECK_EQ(tog_val[ep_a], exp_tog_a,
                     $sformatf("[%s] out_data_toggle[ep_a=%0d] should remain %0b",
                               ctx, ep_a, exp_tog_a))
        `DV_CHECK_EQ(tog_val[ep_b], exp_tog_b,
                     $sformatf("[%s] out_data_toggle[ep_b=%0d] should remain %0b",
                               ctx, ep_b, exp_tog_b))
    endtask : check_toggle_drop_invariants

    // Send OUT token + DATA0/DATA1 packet and verify DUT responds with PID_ACK
    // (both valid OUT packets and bad-toggle duplicate OUT packets receive ACK per USB 2.0 spec).
    virtual task send_out_data_expect_ack(bit [3:0]                  target_ep,
                                          usb_transaction::usb_pid_e data_pid,
                                          output int unsigned        sent_len,
                                          input  string              ctx);
        usb_transaction   req, usb_rsp;
        uvm_sequence_item rsp_base;

        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == target_ep;
        })
        req = usb_transaction::type_id::create({ctx, "_data_req"});
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == data_pid;
            req.data.size() inside {[1:64]};
        )
        req.want_rsp = 1'b1;
        sent_len     = req.data.size();
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base),
                        $sformatf("[%s] Failed to cast response", ctx))
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b0,
                     $sformatf("[%s] DUT did not respond to %s", ctx, data_pid.name()))
        `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK,
                     $sformatf("[%s] Expected ACK, got %s", ctx, usb_rsp.pid.name()))
    endtask : send_out_data_expect_ack

    // Pop a validly accepted OUT packet from rxfifo, verify metadata & toggles,
    // and clear IntrPktReceived.
    virtual task pop_and_check_valid_rx(bit [3:0]    target_ep,
                                        bit [4:0]    exp_buf,
                                        int unsigned exp_len,
                                        bit          exp_tog_a,
                                        bit          exp_tog_b,
                                        string       ctx);
        uvm_reg_data_t rxfifo_val, tog_val;

        csr_spinwait(.ptr(ral.usbstat.rx_empty), .exp_data(1'b0));
        csr_rd(.ptr(ral.rxfifo),          .value(rxfifo_val));
        csr_rd(.ptr(ral.out_data_toggle), .value(tog_val));

        `DV_CHECK_EQ(get_field_val(ral.rxfifo.buffer, rxfifo_val), exp_buf,
                     $sformatf("[%s] rxfifo.buffer mismatch", ctx))
        `DV_CHECK_EQ(get_field_val(ral.rxfifo.ep, rxfifo_val), target_ep,
                     $sformatf("[%s] rxfifo.ep mismatch", ctx))
        `DV_CHECK_EQ(get_field_val(ral.rxfifo.size, rxfifo_val), exp_len,
                     $sformatf("[%s] rxfifo.size mismatch", ctx))
        `DV_CHECK_EQ(tog_val[ep_a], exp_tog_a,
                     $sformatf("[%s] out_data_toggle[ep_a=%0d] mismatch", ctx, ep_a))
        `DV_CHECK_EQ(tog_val[ep_b], exp_tog_b,
                     $sformatf("[%s] out_data_toggle[ep_b=%0d] mismatch", ctx, ep_b))

        csr_wr(.ptr(ral.intr_state), .value(32'h1 << IntrPktReceived));
    endtask : pop_and_check_valid_rx

    virtual task body();
        usb_transaction req;
        int unsigned    sent_len;

        `DV_CHECK_FATAL(this.randomize(ep_a, ep_b, out_buf_a, out_buf_b),
                        "Failed to randomize test parameters")

        `uvm_info(get_type_name(),
                  $sformatf("Starting usbdev_invalid_data1_data0_toggle_test_vseq: ep_a=%0d, ep_b=%0d, out_buf_a=%0d, out_buf_b=%0d",
                            ep_a, ep_b, out_buf_a, out_buf_b), UVM_LOW)

        // 1. Bus Reset to move LinkPowered -> LinkActiveNoSOF and clear all data toggles to 0
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_BUS_RESET;
        })
        cfg.clk_rst_vif.wait_clks(16);

        csr_wr(.ptr(ral.usbctrl),
               .value((uvm_reg_data_t'(DEV_ADDR) << ral.usbctrl.device_address.get_lsb_pos()) |
                      (uvm_reg_data_t'(1'b1)     << ral.usbctrl.enable.get_lsb_pos())),
               .predict(1'b1));

        // 2. Enable ep_a and ep_b for OUT reception and supply out_buf_a
        csr_wr(.ptr(ral.ep_out_enable[0]), .value((32'h1 << ep_a) | (32'h1 << ep_b)));
        csr_wr(.ptr(ral.rxenable_out),     .value((32'h1 << ep_a) | (32'h1 << ep_b)));
        csr_wr(.ptr(ral.avoutbuffer),      .value(out_buf_a));

        // 3. Clear pending interrupts and enable IntrLinkOutErr
        csr_wr(.ptr(ral.intr_state),
               .value((32'h1 << IntrLinkOutErr) | (32'h1 << IntrPktReceived)));
        csr_wr(.ptr(ral.intr_enable), .value(32'h1 << IntrLinkOutErr));

        check_link_out_err(1'b0, "Baseline");
        check_toggle_drop_invariants(1'b0, 1'b0, 1, "Baseline");

        // =====================================================================
        // Phase 1: Initial Unexpected DATA1 (DUT expects DATA0 after reset)
        // =====================================================================
        `uvm_info(get_type_name(), "=== Phase 1: Initial Unexpected DATA1 (expecting DATA0) ===", UVM_LOW)

        send_out_data_expect_ack(ep_a, usb_transaction::PID_DATA1, sent_len, "Phase1_BadDATA1");
        check_link_out_err(1'b1, "Phase1_BadDATA1");
        check_toggle_drop_invariants(1'b0, 1'b0, 1, "Phase1_BadDATA1");
        clear_and_check_link_out_err("Phase1_BadDATA1");

        // =====================================================================
        // Phase 2: Consecutive DATA0 Packets Without Toggling (DATA0 -> DATA0 -> DATA0)
        // =====================================================================
        `uvm_info(get_type_name(), "=== Phase 2: Valid DATA0 + 2 Duplicate DATA0 Packets ===", UVM_LOW)

        // 2a. Valid DATA0 -> accepted, toggle flips 0 -> 1, link_out_err stays 0
        send_out_data_expect_ack(ep_a, usb_transaction::PID_DATA0, sent_len, "Phase2a_GoodDATA0");
        check_link_out_err(1'b0, "Phase2a_GoodDATA0");
        pop_and_check_valid_rx(ep_a, out_buf_a, sent_len, 1'b1, 1'b0, "Phase2a_GoodDATA0");
        csr_wr(.ptr(ral.avoutbuffer), .value(out_buf_a));

        // 2b. Two consecutive duplicate DATA0 packets (expecting DATA1)
        for (int rep = 1; rep <= 2; rep++) begin
            string ctx = $sformatf("Phase2b_DupDATA0_%0d", rep);
            send_out_data_expect_ack(ep_a, usb_transaction::PID_DATA0, sent_len, ctx);
            check_link_out_err(1'b1, ctx);
            check_toggle_drop_invariants(1'b1, 1'b0, 1, ctx);
            clear_and_check_link_out_err(ctx);
        end

        // =====================================================================
        // Phase 3: Consecutive DATA1 Packets Without Toggling (DATA1 -> DATA1 -> DATA1)
        // =====================================================================
        `uvm_info(get_type_name(), "=== Phase 3: Valid DATA1 + 2 Duplicate DATA1 Packets ===", UVM_LOW)

        // 3a. Valid DATA1 -> accepted, toggle flips 1 -> 0, link_out_err stays 0
        send_out_data_expect_ack(ep_a, usb_transaction::PID_DATA1, sent_len, "Phase3a_GoodDATA1");
        check_link_out_err(1'b0, "Phase3a_GoodDATA1");
        pop_and_check_valid_rx(ep_a, out_buf_a, sent_len, 1'b0, 1'b0, "Phase3a_GoodDATA1");
        csr_wr(.ptr(ral.avoutbuffer), .value(out_buf_a));

        // 3b. Two consecutive duplicate DATA1 packets (expecting DATA0)
        for (int rep = 1; rep <= 2; rep++) begin
            string ctx = $sformatf("Phase3b_DupDATA1_%0d", rep);
            send_out_data_expect_ack(ep_a, usb_transaction::PID_DATA1, sent_len, ctx);
            check_link_out_err(1'b1, ctx);
            check_toggle_drop_invariants(1'b0, 1'b0, 1, ctx);
            clear_and_check_link_out_err(ctx);
        end

        // =====================================================================
        // Phase 4: Multi-Endpoint Isolation (ep_b) & Clean Recovery (ep_a)
        // =====================================================================
        `uvm_info(get_type_name(), "=== Phase 4: Multi-EP Isolation & Recovery ===", UVM_LOW)

        // 4a. Valid DATA0 on ep_b -> proves ep_b toggle stayed 0 despite all ep_a errors
        send_out_data_expect_ack(ep_b, usb_transaction::PID_DATA0, sent_len, "Phase4a_EpB_GoodDATA0");
        check_link_out_err(1'b0, "Phase4a_EpB_GoodDATA0");
        pop_and_check_valid_rx(ep_b, out_buf_a, sent_len, 1'b0, 1'b1, "Phase4a_EpB_GoodDATA0");

        // 4b. Supply out_buf_b and send valid DATA0 on ep_a -> clean recovery, ep_a flips 0 -> 1
        csr_wr(.ptr(ral.avoutbuffer), .value(out_buf_b));
        send_out_data_expect_ack(ep_a, usb_transaction::PID_DATA0, sent_len, "Phase4b_EpA_RecoveryDATA0");
        check_link_out_err(1'b0, "Phase4b_EpA_RecoveryDATA0");
        pop_and_check_valid_rx(ep_a, out_buf_b, sent_len, 1'b1, 1'b1, "Phase4b_EpA_RecoveryDATA0");

        // Final cleanup
        csr_wr(.ptr(ral.intr_enable), .value(32'h0));

        `uvm_info(get_type_name(), "usbdev_invalid_data1_data0_toggle_test_vseq PASSED!", UVM_LOW)
    endtask : body

endclass : usbdev_invalid_data1_data0_toggle_test_vseq

