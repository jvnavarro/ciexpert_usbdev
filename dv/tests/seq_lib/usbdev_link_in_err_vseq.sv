// Verify that link_in_err asserts when an IN transaction fails to receive a
// valid ACK handshake (unexpected PID, invalid CRC16, ACK timeout, or
// immediate new IN token), that rollback preserves buffer/toggle/pkt_sent
// invariants, and that subsequent retry + ACK completes cleanly on both
// DATA0 and DATA1 across randomized endpoints.
class usbdev_link_in_err_vseq extends usbdev_base_vseq;
    `uvm_object_utils(usbdev_link_in_err_vseq)

    localparam bit [6:0] DEV_ADDR = 7'h12;

    rand bit [3:0] ep;
    rand bit [4:0] in_buf;
    rand byte      payload[];

    constraint ep_c      { ep inside {[0:11]}; }
    constraint payload_c { payload.size() inside {[1:64]}; }

    function new(string name = "usbdev_link_in_err_vseq");
        super.new(name);
    endfunction

    // Pack payload bytes little-endian into packet SRAM buffer 'buf_id' and
    // arm configin[target_ep] (buffer, size, rdy=1) in a single CSR write.
    virtual task arm_in_endpoint(bit [3:0] target_ep, bit [4:0] buf_id, byte data[]);
        int num_words = (data.size() + 3) / 4;
        for (int w = 0; w < num_words; w++) begin
            bit [31:0] word = 32'h0;
            for (int b = 0; b < 4; b++) begin
                if (4*w + b < data.size()) begin
                    word[8*b +: 8] = data[4*w + b];
                end
            end
            mem_wr(.ptr(ral.buffer), .offset(buf_id * 16 + w), .data(word));
        end

        ral.configin[target_ep].buffer.set(buf_id);
        ral.configin[target_ep].size.set(data.size());
        ral.configin[target_ep].rdy.set(1'b1);
        csr_update(ral.configin[target_ep]);
    endtask : arm_in_endpoint

    // Send an IN token to (DEV_ADDR, target_ep) and verify the DUT responds
    // with exp_pid (DATA0/DATA1) and the exact expected payload bytes.
    virtual task send_in_and_check_data(bit [3:0]                  target_ep,
                                        usb_transaction::usb_pid_e exp_pid,
                                        byte                       exp_data[],
                                        string                     ctx);
        usb_transaction   req, usb_rsp;
        uvm_sequence_item rsp_base;

        req = usb_transaction::type_id::create("in_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_IN;
            req.addr == DEV_ADDR;
            req.endp == target_ep;
        )
        req.want_rsp = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base),
                        $sformatf("[%s] Failed to cast IN response", ctx))
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b0,
                     $sformatf("[%s] DUT did not respond to IN on ep=%0d", ctx, target_ep))
        `DV_CHECK_EQ(usb_rsp.pid, exp_pid,
                     $sformatf("[%s] Expected %s, got %s", ctx, exp_pid.name(), usb_rsp.pid.name()))
        `DV_CHECK_EQ(usb_rsp.data.size(), exp_data.size(),
                     $sformatf("[%s] Payload size mismatch", ctx))
        foreach (exp_data[i]) begin
            `DV_CHECK_EQ(usb_rsp.data[i], exp_data[i],
                         $sformatf("[%s] Payload byte %0d mismatch", ctx, i))
        end
    endtask : send_in_and_check_data

    // Check both intr_state[IntrLinkInErr] and the physical intr_link_in_err_o pin.
    virtual task check_link_in_err(bit exp_val, string ctx);
        uvm_reg_data_t intr_val;
        csr_rd(.ptr(ral.intr_state), .value(intr_val));
        `DV_CHECK_EQ(intr_val[IntrLinkInErr], exp_val,
                     $sformatf("[%s] intr_state[IntrLinkInErr] mismatch", ctx))
        `DV_CHECK_EQ(cfg.intr_vif.pins[IntrLinkInErr], exp_val,
                     $sformatf("[%s] intr_vif.pins[IntrLinkInErr] mismatch", ctx))
    endtask : check_link_in_err

    // Verify all rollback invariants after a failed IN handshake:
    //   1. pkt_sent interrupt did NOT assert
    //   2. in_sent[ep] stayed 0
    //   3. configin[ep].rdy stayed 1 (buffer still armed for retry)
    //   4. in_data_toggle[ep] did NOT flip
    virtual task check_rollback_invariants(bit [3:0] target_ep, bit exp_toggle, string ctx);
        uvm_reg_data_t intr_val, in_sent_val, cfg_val, tog_val;

        csr_rd(.ptr(ral.intr_state),          .value(intr_val));
        csr_rd(.ptr(ral.in_sent[0]),          .value(in_sent_val));
        csr_rd(.ptr(ral.configin[target_ep]), .value(cfg_val));
        csr_rd(.ptr(ral.in_data_toggle),      .value(tog_val));

        `DV_CHECK_EQ(intr_val[IntrPktSent], 1'b0,
                     $sformatf("[%s] pkt_sent should remain 0 on rollback", ctx))
        `DV_CHECK_EQ(in_sent_val[target_ep], 1'b0,
                     $sformatf("[%s] in_sent[%0d] should remain 0 on rollback", ctx, target_ep))
        `DV_CHECK_EQ(get_field_val(ral.configin[target_ep].rdy, cfg_val), 1'b1,
                     $sformatf("[%s] configin[%0d].rdy should remain 1 on rollback", ctx, target_ep))
        `DV_CHECK_EQ(tog_val[target_ep], exp_toggle,
                     $sformatf("[%s] in_data_toggle[%0d] should stay %0b on rollback",
                               ctx, target_ep, exp_toggle))
    endtask : check_rollback_invariants
    
        virtual task body();
        usb_transaction req;

        // Randomize endpoint, SRAM buffer, and payload for this seed
        `DV_CHECK_FATAL(this.randomize(ep, in_buf, payload),
                        "Failed to randomize ep, in_buf, payload")

        `uvm_info(get_type_name(),
                  $sformatf("Starting usbdev_link_in_err_vseq: ep=%0d, in_buf=%0d, len=%0d",
                            ep, in_buf, payload.size()), UVM_LOW)

        // 1. Send USB Bus Reset to bring the DUT from LinkPowered -> LinkActiveNoSOF
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_BUS_RESET;
        })
        // Wait for 2-flop CDC + 6-cycle filter_se0 + ev_reset/clr_devaddr to complete
        // BEFORE writing DEV_ADDR (otherwise ev_reset would wipe device_address back to 0)
        cfg.clk_rst_vif.wait_clks(16);

        // Bus Reset clears usbctrl.device_address to 0, so restore DEV_ADDR with enable=1
        csr_wr(.ptr(ral.usbctrl),
               .value((uvm_reg_data_t'(DEV_ADDR) << ral.usbctrl.device_address.get_lsb_pos()) |
                      (uvm_reg_data_t'(1'b1)     << ral.usbctrl.enable.get_lsb_pos())),
               .predict(1'b1));

        // Enable the randomized IN endpoint
        csr_wr(.ptr(ral.ep_in_enable[0]), .value(32'h1 << ep));

        // Clear any pending interrupts and enable IntrLinkInErr so the physical pin is driven
        csr_wr(.ptr(ral.intr_state),
               .value((32'h1 << IntrLinkInErr) |
                      (32'h1 << IntrPktSent)   |
                      (32'h1 << IntrRxCrcErr)));
        csr_wr(.ptr(ral.intr_enable), .value(32'h1 << IntrLinkInErr));

        // Baseline: link_in_err must start low
        check_link_in_err(1'b0, "Baseline");

        // Phase 1: Unexpected PID (PID_NYET) in Handshake Phase (DATA0)
        `uvm_info(get_type_name(), "=== Phase 1: Unexpected PID (NYET) ===", UVM_LOW)

        arm_in_endpoint(ep, in_buf, payload);

        // Send IN token and verify DUT responds with DATA0 + expected payload
        send_in_and_check_data(ep, usb_transaction::PID_DATA0, payload, "Phase1_IN_DATA0");

        // Respond with unexpected PID_NYET instead of PID_ACK
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_NYET;
        })
        cfg.clk_rst_vif.wait_clks(16);

        check_link_in_err(1'b1, "Phase1_NYET_IntrAsserted");
        check_rollback_invariants(ep, 1'b0, "Phase1_NYET_Rollback");

        // Clear IntrLinkInErr (W1C) and verify it deasserts cleanly
        csr_wr(.ptr(ral.intr_state), .value(32'h1 << IntrLinkInErr));
        cfg.clk_rst_vif.wait_clks(2);
        check_link_in_err(1'b0, "Phase1_NYET_IntrCleared");

        // Phase 2a: Invalid CRC16 Packet in Handshake Phase 
        `uvm_info(get_type_name(), "=== Phase 2a: Invalid CRC16 in Handshake Phase ===", UVM_LOW)

        // Buffer is still armed from Phase 1 rollback: DUT must retransmit DATA0 + payload
        send_in_and_check_data(ep, usb_transaction::PID_DATA0, payload, "Phase2a_IN_DATA0");

        // Respond with a DATA0 packet carrying a corrupted CRC16 instead of ACK
        req = usb_transaction::type_id::create("bad_crc_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA0;
            req.data.size() inside {[1:4]};
        )
        req.corrupt_crc = 1'b1;
        req.want_rsp    = 1'b0;
        finish_item(req);
        cfg.clk_rst_vif.wait_clks(16);

        check_link_in_err(1'b1, "Phase2a_BadCRC16_IntrAsserted");
        begin
            uvm_reg_data_t intr_val;
            csr_rd(.ptr(ral.intr_state), .value(intr_val));
            `DV_CHECK_EQ(intr_val[IntrRxCrcErr], 1'b1,
                         "[Phase2a_BadCRC16] intr_state[IntrRxCrcErr] should assert on bad CRC16")
        end
        check_rollback_invariants(ep, 1'b0, "Phase2a_BadCRC16_Rollback");

        // Clear IntrLinkInErr and IntrRxCrcErr (W1C)
        csr_wr(.ptr(ral.intr_state),
               .value((32'h1 << IntrLinkInErr) | (32'h1 << IntrRxCrcErr)));
        cfg.clk_rst_vif.wait_clks(2);
        check_link_in_err(1'b0, "Phase2a_BadCRC16_IntrCleared");

        // Phase 2b: ACK Timeout in StWaitAckStart 
        `uvm_info(get_type_name(), "=== Phase 2b: ACK Timeout (No Handshake) ===", UVM_LOW)

        send_in_and_check_data(ep, usb_transaction::PID_DATA0, payload, "Phase2b_IN_DATA0");

        // Hold bus idle for 25 bit times (> 18-bit-time AckTimeoutCnt) without sending ACK
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind      == usb_transaction::USB_ITEM_IDLE;
            idle_bits == 25;
        })
        cfg.clk_rst_vif.wait_clks(8);

        check_link_in_err(1'b1, "Phase2b_Timeout_IntrAsserted");
        check_rollback_invariants(ep, 1'b0, "Phase2b_Timeout_Rollback");

        csr_wr(.ptr(ral.intr_state), .value(32'h1 << IntrLinkInErr));
        cfg.clk_rst_vif.wait_clks(2);
        check_link_in_err(1'b0, "Phase2b_Timeout_IntrCleared");

        // Phase 2c: Immediate New IN Token (Missing Handshake) + ACK Recovery
        `uvm_info(get_type_name(), "=== Phase 2c: Immediate New IN Token + ACK Recovery (DATA0) ===", UVM_LOW)

        // 1st IN token: DUT sends DATA0 + payload and enters StWaitAckStart
        send_in_and_check_data(ep, usb_transaction::PID_DATA0, payload, "Phase2c_IN_First");

        // Skip handshake and immediately send an IN token to a disabled endpoint:
        // Hits StWaitAck && in_token_received -> rollback_in_xact=1 (link_in_err) and
        // returns to StIdle (resetting in_ep_get_addr_o to 0 for the subsequent retry).
        begin
            bit [3:0] inactive_ep = (ep + 4'd1) % 12;
            req = usb_transaction::type_id::create("immediate_in_req");
            start_item(req, -1, p_sequencer.usb20_sequencer_h);
            `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
                req.kind == usb_transaction::USB_ITEM_NORMAL;
                req.pid  == usb_transaction::PID_IN;
                req.addr == DEV_ADDR;
                req.endp == inactive_ep;
            )
            req.want_rsp = 1'b0;
            finish_item(req);
        end
        cfg.clk_rst_vif.wait_clks(16);

        check_link_in_err(1'b1, "Phase2c_ImmediateIN_IntrAsserted");
        check_rollback_invariants(ep, 1'b0, "Phase2c_ImmediateIN_Rollback");

        csr_wr(.ptr(ral.intr_state), .value(32'h1 << IntrLinkInErr));
        cfg.clk_rst_vif.wait_clks(2);
        check_link_in_err(1'b0, "Phase2c_ImmediateIN_IntrCleared");

        // Now retry IN on 'ep' and complete cleanly with a valid PID_ACK
        send_in_and_check_data(ep, usb_transaction::PID_DATA0, payload, "Phase2c_IN_Retry_DATA0");

        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_ACK;
        })
        cfg.clk_rst_vif.wait_clks(16);

        // Verify valid ACK completed cleanly without triggering link_in_err
        check_link_in_err(1'b0, "Phase2c_Recovery_NoErr");
        begin
            uvm_reg_data_t intr_val, in_sent_val, cfg_val, tog_val;
            csr_rd(.ptr(ral.intr_state),     .value(intr_val));
            csr_rd(.ptr(ral.in_sent[0]),     .value(in_sent_val));
            csr_rd(.ptr(ral.configin[ep]),   .value(cfg_val));
            csr_rd(.ptr(ral.in_data_toggle), .value(tog_val));

            `DV_CHECK_EQ(intr_val[IntrPktSent], 1'b1,
                         "[Phase2c_Recovery] pkt_sent should assert after valid ACK")
            `DV_CHECK_EQ(in_sent_val[ep], 1'b1,
                         $sformatf("[Phase2c_Recovery] in_sent[%0d] should be 1 after valid ACK", ep))
            `DV_CHECK_EQ(get_field_val(ral.configin[ep].rdy, cfg_val), 1'b0,
                         $sformatf("[Phase2c_Recovery] configin[%0d].rdy should clear to 0 after ACK", ep))
            `DV_CHECK_EQ(tog_val[ep], 1'b1,
                         $sformatf("[Phase2c_Recovery] in_data_toggle[%0d] should flip to 1 after DATA0 ACK", ep))
        end

        // Clear IntrPktSent and in_sent[ep] (W1C)
        csr_wr(.ptr(ral.intr_state), .value(32'h1 << IntrPktSent));
        csr_wr(.ptr(ral.in_sent[0]), .value(32'h1 << ep));
        cfg.clk_rst_vif.wait_clks(2);

        // Phase 3: Error + Retry Recovery on DATA1 
        `uvm_info(get_type_name(), "=== Phase 3: Error (NAK) + Recovery on DATA1 ===", UVM_LOW)

        // Pick a fresh random buffer and payload for the DATA1 transfer
        `DV_CHECK_FATAL(this.randomize(in_buf, payload),
                        "Failed to re-randomize in_buf and payload for Phase 3")

        arm_in_endpoint(ep, in_buf, payload);

        // 1. Send IN -> DUT must send DATA1 + new payload
        send_in_and_check_data(ep, usb_transaction::PID_DATA1, payload, "Phase3_IN_DATA1");

        // 2. Host responds with PID_NAK -> triggers link_in_err (and event_nak_in_o),
        //    preserving toggle=1 and configin[ep].rdy=1
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_NAK;
        })
        cfg.clk_rst_vif.wait_clks(16);

        check_link_in_err(1'b1, "Phase3_DATA1_NAK_IntrAsserted");
        check_rollback_invariants(ep, 1'b1, "Phase3_DATA1_NAK_Rollback");

        csr_wr(.ptr(ral.intr_state), .value(32'h1 << IntrLinkInErr));
        cfg.clk_rst_vif.wait_clks(2);
        check_link_in_err(1'b0, "Phase3_DATA1_NAK_IntrCleared");

        // 3. Retry IN -> DUT must retransmit DATA1 + exact same payload, then ACK succeeds
        send_in_and_check_data(ep, usb_transaction::PID_DATA1, payload, "Phase3_IN_DATA1_Retry");

        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_ACK;
        })
        cfg.clk_rst_vif.wait_clks(16);

        // On a valid ACK, link_in_err must stay 0, pkt_sent/in_sent must assert,
        // rdy must clear, and toggle must flip 1 -> 0.
        check_link_in_err(1'b0, "Phase3_DATA1_ACK_NoErr");
        begin
            uvm_reg_data_t intr_val, in_sent_val, cfg_val, tog_val;
            csr_rd(.ptr(ral.intr_state),     .value(intr_val));
            csr_rd(.ptr(ral.in_sent[0]),     .value(in_sent_val));
            csr_rd(.ptr(ral.configin[ep]),   .value(cfg_val));
            csr_rd(.ptr(ral.in_data_toggle), .value(tog_val));

            `DV_CHECK_EQ(intr_val[IntrPktSent], 1'b1,
                         "[Phase3_DATA1_ACK] pkt_sent should assert after valid ACK")
            `DV_CHECK_EQ(in_sent_val[ep], 1'b1,
                         $sformatf("[Phase3_DATA1_ACK] in_sent[%0d] should be 1 after ACK", ep))
            `DV_CHECK_EQ(get_field_val(ral.configin[ep].rdy, cfg_val), 1'b0,
                         $sformatf("[Phase3_DATA1_ACK] configin[%0d].rdy should clear to 0", ep))
            `DV_CHECK_EQ(tog_val[ep], 1'b0,
                         $sformatf("[Phase3_DATA1_ACK] in_data_toggle[%0d] should flip back to 0", ep))
        end

        // Final cleanup
        csr_wr(.ptr(ral.intr_state),  .value(32'h1 << IntrPktSent));
        csr_wr(.ptr(ral.in_sent[0]),  .value(32'h1 << ep));
        csr_wr(.ptr(ral.intr_enable), .value(32'h0));

        `uvm_info(get_type_name(), "usbdev_link_in_err_vseq PASSED!", UVM_LOW)
    endtask : body

endclass : usbdev_link_in_err_vseq