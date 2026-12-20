// Verify that rx_pid_err asserts whenever a packet arrives with invalid PID
// check bits (upper 4 bits not complementing lower 4 bits), covering all 3
// packet classes (Token, Data, Handshake) and all 4 individual check bits,
// verifying silent drop invariants and clean post-error recovery.
class usbdev_rx_pid_err_vseq extends usbdev_base_vseq;
    `uvm_object_utils(usbdev_rx_pid_err_vseq)

    localparam bit [6:0] DEV_ADDR = 7'h12;

    rand bit [3:0] ep;
    rand bit [4:0] out_buf, setup_buf, in_buf;
    rand bit [3:0] rand_pid_mask;

    constraint ep_c       { ep inside {[0:11]}; }
    constraint bufs_c     { unique {out_buf, setup_buf, in_buf}; }
    constraint pid_mask_c { rand_pid_mask != 4'h0; }

    function new(string name = "usbdev_rx_pid_err_vseq");
        super.new(name);
    endfunction

    // Check both intr_state[IntrRxPidErr] and the physical intr_rx_pid_err_o pin.
    virtual task check_rx_pid_err(bit exp_val, string ctx);
        uvm_reg_data_t intr_val;
        csr_rd(.ptr(ral.intr_state), .value(intr_val));
        `DV_CHECK_EQ(intr_val[IntrRxPidErr], exp_val,
                     $sformatf("[%s] intr_state[IntrRxPidErr] mismatch", ctx))
        `DV_CHECK_EQ(cfg.intr_vif.pins[IntrRxPidErr], exp_val,
                     $sformatf("[%s] intr_vif.pins[IntrRxPidErr] mismatch", ctx))
    endtask : check_rx_pid_err

    // Write-1-to-clear IntrRxPidErr and verify both register and pin return to 0.
    virtual task clear_and_check_rx_pid_err(string ctx);
        csr_wr(.ptr(ral.intr_state), .value(32'h1 << IntrRxPidErr));
        cfg.clk_rst_vif.wait_clks(2);
        check_rx_pid_err(1'b0, {ctx, "_Cleared"});
    endtask : clear_and_check_rx_pid_err

    // Verify the DUT silently dropped the invalid-PID packet:
    //   1. RX FIFO is still empty and pkt_received did not assert
    //   2. Available OUT and SETUP buffers were NOT consumed (still depth 1)
    //   3. out_data_toggle[ep] did NOT flip
    virtual task check_rx_silent_drop(bit exp_out_toggle, string ctx);
        uvm_reg_data_t stat_val, intr_val, tog_val;

        csr_rd(.ptr(ral.usbstat),         .value(stat_val));
        csr_rd(.ptr(ral.intr_state),      .value(intr_val));
        csr_rd(.ptr(ral.out_data_toggle), .value(tog_val));

        `DV_CHECK_EQ(get_field_val(ral.usbstat.rx_empty, stat_val), 1'b1,
                     $sformatf("[%s] usbstat.rx_empty should remain 1", ctx))
        `DV_CHECK_EQ(intr_val[IntrPktReceived], 1'b0,
                     $sformatf("[%s] pkt_received should remain 0", ctx))
        `DV_CHECK_EQ(get_field_val(ral.usbstat.av_out_depth, stat_val), 1,
                     $sformatf("[%s] av_out_depth should remain 1", ctx))
        `DV_CHECK_EQ(get_field_val(ral.usbstat.av_setup_depth, stat_val), 1,
                     $sformatf("[%s] av_setup_depth should remain 1", ctx))
        `DV_CHECK_EQ(tog_val[ep], exp_out_toggle,
                     $sformatf("[%s] out_data_toggle[%0d] should remain %0b",
                               ctx, ep, exp_out_toggle))
    endtask : check_rx_silent_drop

    virtual task body();
        usb_transaction   req, usb_rsp;
        uvm_sequence_item rsp_base;

        `DV_CHECK_FATAL(this.randomize(ep, out_buf, setup_buf, in_buf, rand_pid_mask),
                        "Failed to randomize test parameters")

        `uvm_info(get_type_name(),
                  $sformatf("Starting usbdev_rx_pid_err_vseq: ep=%0d, out_buf=%0d, setup_buf=%0d, in_buf=%0d, rand_mask=4'b%04b",
                            ep, out_buf, setup_buf, in_buf, rand_pid_mask), UVM_LOW)

        // 1. Bus Reset to move LinkPowered -> LinkActiveNoSOF, then wait for
        //    filter_se0 + ev_reset/clr_devaddr to complete before restoring DEV_ADDR.
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_BUS_RESET;
        })
        cfg.clk_rst_vif.wait_clks(16);

        csr_wr(.ptr(ral.usbctrl),
               .value((uvm_reg_data_t'(DEV_ADDR) << ral.usbctrl.device_address.get_lsb_pos()) |
                      (uvm_reg_data_t'(1'b1)     << ral.usbctrl.enable.get_lsb_pos())),
               .predict(1'b1));

        // 2. Enable ep for OUT, SETUP, and IN; supply AV buffers and arm IN endpoint
        csr_wr(.ptr(ral.ep_out_enable[0]),  .value(32'h1 << ep));
        csr_wr(.ptr(ral.rxenable_out),      .value(32'h1 << ep));
        csr_wr(.ptr(ral.rxenable_setup[0]), .value(32'h1 << ep));
        csr_wr(.ptr(ral.ep_in_enable[0]),   .value(32'h1 << ep));

        csr_wr(.ptr(ral.avoutbuffer),   .value(out_buf));
        csr_wr(.ptr(ral.avsetupbuffer), .value(setup_buf));

        ral.configin[ep].buffer.set(in_buf);
        ral.configin[ep].size.set(7'd4);
        ral.configin[ep].rdy.set(1'b1);
        csr_update(ral.configin[ep]);

        // 3. Clear pending interrupts and enable IntrRxPidErr
        csr_wr(.ptr(ral.intr_state),
               .value((32'h1 << IntrRxPidErr) | (32'h1 << IntrPktReceived)));
        csr_wr(.ptr(ral.intr_enable), .value(32'h1 << IntrRxPidErr));

        check_rx_pid_err(1'b0, "Baseline");
        check_rx_silent_drop(1'b0, "Baseline");

        // Tell usb20_monitor that host-driven invalid PIDs are intentional during error injection
        cfg.m_usb20_agent_cfg.allow_invalid_pid = 1'b1;

        // Phase 1: Invalid PID on Token Packets (Check Bits 0, 1, 2 Flipped)
        `uvm_info(get_type_name(), "=== Phase 1: Invalid PID on OUT, SETUP, IN Tokens ===", UVM_LOW)

        // 1a. Invalid PID on OUT token (flip check bit 0: 4'b0001)
        req = usb_transaction::type_id::create("bad_out_pid_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_OUT;
            req.addr == DEV_ADDR;
            req.endp == ep;
        )
        req.corrupt_pid_mask = 4'b0001;
        finish_item(req);
        cfg.clk_rst_vif.wait_clks(8);

        check_rx_pid_err(1'b1, "Phase1a_BadPID_OUT");
        check_rx_silent_drop(1'b0, "Phase1a_BadPID_OUT");
        clear_and_check_rx_pid_err("Phase1a_BadPID_OUT");

        // 1b. Invalid PID on SETUP token (flip check bit 1: 4'b0010)
        req = usb_transaction::type_id::create("bad_setup_pid_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_SETUP;
            req.addr == DEV_ADDR;
            req.endp == ep;
        )
        req.corrupt_pid_mask = 4'b0010;
        finish_item(req);
        cfg.clk_rst_vif.wait_clks(8);

        check_rx_pid_err(1'b1, "Phase1b_BadPID_SETUP");
        check_rx_silent_drop(1'b0, "Phase1b_BadPID_SETUP");
        clear_and_check_rx_pid_err("Phase1b_BadPID_SETUP");

        // 1c. Invalid PID on IN token (flip check bit 2: 4'b0100) -> DUT must NOT send DATA0
        req = usb_transaction::type_id::create("bad_in_pid_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_IN;
            req.addr == DEV_ADDR;
            req.endp == ep;
        )
        req.corrupt_pid_mask = 4'b0100;
        req.want_rsp         = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase1c_BadPID_IN] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                     "[Phase1c_BadPID_IN] DUT must ignore bad-PID IN token (no response)")

        check_rx_pid_err(1'b1, "Phase1c_BadPID_IN");
        clear_and_check_rx_pid_err("Phase1c_BadPID_IN");

        // Phase 2: Invalid PID on Data (Check Bit 3) & Handshake (Random Mask)
        //          + Valid OUT + DATA0 Recovery
        `uvm_info(get_type_name(), "=== Phase 2: Invalid PID on DATA0 & Handshake + Recovery ===", UVM_LOW)

        // 2a. Valid OUT token + Invalid PID on DATA0 (flip check bit 3: 4'b1000)
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        req = usb_transaction::type_id::create("bad_data0_pid_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA0;
            req.data.size() inside {[1:64]};
        )
        req.corrupt_pid_mask = 4'b1000;
        req.want_rsp         = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase2a_BadPID_DATA0] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                     "[Phase2a_BadPID_DATA0] DUT must not ACK a bad-PID DATA0 packet")

        check_rx_pid_err(1'b1, "Phase2a_BadPID_DATA0");
        check_rx_silent_drop(1'b0, "Phase2a_BadPID_DATA0");
        clear_and_check_rx_pid_err("Phase2a_BadPID_DATA0");

        // 2b. Invalid PID on Handshake packet (ACK with random non-zero check-bit mask)
        req = usb_transaction::type_id::create("bad_ack_pid_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_ACK;
        )
        req.corrupt_pid_mask = rand_pid_mask;
        finish_item(req);
        cfg.clk_rst_vif.wait_clks(8);

        check_rx_pid_err(1'b1, "Phase2b_BadPID_ACK");
        check_rx_silent_drop(1'b0, "Phase2b_BadPID_ACK");
        clear_and_check_rx_pid_err("Phase2b_BadPID_ACK");

        // Restore strict monitor PID checking before valid recovery traffic
        cfg.m_usb20_agent_cfg.allow_invalid_pid = 1'b0;

        // 2c. Valid OUT + Valid DATA0 -> must ACK cleanly with rx_pid_err == 0
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        req = usb_transaction::type_id::create("good_data0_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA0;
            req.data.size() inside {[1:64]};
        )
        req.corrupt_pid_mask = 4'h0;
        req.want_rsp         = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase2c_GoodDATA0] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b0, "[Phase2c_GoodDATA0] DUT did not respond to valid DATA0")
        `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK,
                     $sformatf("[Phase2c_GoodDATA0] Expected ACK, got %s", usb_rsp.pid.name()))
        check_rx_pid_err(1'b0, "Phase2c_GoodDATA0");

        begin
            uvm_reg_data_t rxfifo_val, tog_val;
            csr_spinwait(.ptr(ral.usbstat.rx_empty), .exp_data(1'b0));
            csr_rd(.ptr(ral.rxfifo),          .value(rxfifo_val));
            csr_rd(.ptr(ral.out_data_toggle), .value(tog_val));

            `DV_CHECK_EQ(get_field_val(ral.rxfifo.buffer, rxfifo_val), out_buf,
                         "[Phase2c_GoodDATA0] rxfifo.buffer mismatch")
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.ep, rxfifo_val), ep,
                         "[Phase2c_GoodDATA0] rxfifo.ep mismatch")
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.size, rxfifo_val), req.data.size(),
                         "[Phase2c_GoodDATA0] rxfifo.size mismatch")
            `DV_CHECK_EQ(tog_val[ep], 1'b1,
                         "[Phase2c_GoodDATA0] out_data_toggle should flip to 1 after valid DATA0")
        end

        // Final cleanup
        csr_wr(.ptr(ral.intr_state),  .value(32'h1 << IntrPktReceived));
        csr_wr(.ptr(ral.intr_enable), .value(32'h0));

        `uvm_info(get_type_name(), "usbdev_rx_pid_err_vseq PASSED!", UVM_LOW)
    endtask : body

endclass : usbdev_rx_pid_err_vseq