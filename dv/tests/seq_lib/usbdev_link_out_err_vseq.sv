// Verify that link_out_err asserts whenever an OUT transaction starts receiving
// its DATA phase and is subsequently rolled back due to an error:
//   - Phase 1a: avoutbuffer empty (NAK + link_out_err)
//   - Phase 1b: bad data toggle (ACK + link_out_err, silent drop)
//   - Phase 1c: invalid CRC16 on DATA0 (no response + link_out_err + rx_crc_err)
//   - Phase 1d: unexpected non-DATA token (OUT after OUT -> non_data_packet_received)
//   - Phase 1e: invalid PID in DATA phase (no response + link_out_err + rx_pid_err)
//   - Phase 2 : RX FIFO full (7 valid OUT packets fill OUT capacity -> 8th NAKs + link_out_err)
//   - Phase 3 : clean post-error recovery after draining RX FIFO
class usbdev_link_out_err_vseq extends usbdev_base_vseq;
    `uvm_object_utils(usbdev_link_out_err_vseq)

    localparam bit [6:0]    DEV_ADDR      = 7'h12;
    // RX FIFO has 8 entries total; the 8th slot is reserved for SETUP packets,
    // so OUT transactions block (NAK + link_out_err) once rx_depth reaches 7.
    localparam int unsigned MAX_OUT_RX_DEPTH = 7;

    rand bit [3:0] ep;
    rand bit [4:0] bufs[MAX_OUT_RX_DEPTH + 1]; // 7 buffers to fill RX FIFO + 1 spare
    rand bit [3:0] rand_pid_mask;

    constraint ep_c       { ep inside {[0:11]}; }
    constraint bufs_c     { unique {bufs}; }
    constraint pid_mask_c { rand_pid_mask != 4'h0; }

    function new(string name = "usbdev_link_out_err_vseq");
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

    // Write-1-to-clear IntrLinkOutErr (and optional extra error bits) and verify
    // both register and physical pin return to 0.
    virtual task clear_and_check_link_out_err(string ctx, bit [31:0] extra_w1c = 32'h0);
        csr_wr(.ptr(ral.intr_state), .value((32'h1 << IntrLinkOutErr) | extra_w1c));
        cfg.clk_rst_vif.wait_clks(2);
        check_link_out_err(1'b0, {ctx, "_Cleared"});
    endtask : clear_and_check_link_out_err

    // Verify rollback invariants after a dropped OUT transaction:
    //   1. RX FIFO depth matches exp_rx_depth
    //   2. Available OUT buffer depth matches exp_av_out_depth (buffer not consumed)
    //   3. out_data_toggle[ep] matches exp_out_toggle (toggle did not flip)
    virtual task check_out_rollback_invariants(int unsigned exp_rx_depth,
                                               int unsigned exp_av_out_depth,
                                               bit          exp_out_toggle,
                                               string       ctx);
        uvm_reg_data_t stat_val, tog_val;

        csr_rd(.ptr(ral.usbstat),         .value(stat_val));
        csr_rd(.ptr(ral.out_data_toggle), .value(tog_val));

        `DV_CHECK_EQ(get_field_val(ral.usbstat.rx_depth, stat_val), exp_rx_depth,
                     $sformatf("[%s] usbstat.rx_depth mismatch", ctx))
        `DV_CHECK_EQ(get_field_val(ral.usbstat.av_out_depth, stat_val), exp_av_out_depth,
                     $sformatf("[%s] usbstat.av_out_depth mismatch", ctx))
        `DV_CHECK_EQ(tog_val[ep], exp_out_toggle,
                     $sformatf("[%s] out_data_toggle[%0d] should remain %0b",
                               ctx, ep, exp_out_toggle))
    endtask : check_out_rollback_invariants

    virtual task body();
        usb_transaction   req, usb_rsp;
        uvm_sequence_item rsp_base;
        bit               exp_toggle;

        `DV_CHECK_FATAL(this.randomize(ep, bufs, rand_pid_mask),
                        "Failed to randomize test parameters")

        `uvm_info(get_type_name(),
                  $sformatf("Starting usbdev_link_out_err_vseq: ep=%0d, rand_pid_mask=4'b%04b",
                            ep, rand_pid_mask), UVM_LOW)

        // 1. Bus Reset to move LinkPowered -> LinkActiveNoSOF, then wait for
        //    filter_se0 + ev_reset/clr_devaddr to complete before setting DEV_ADDR.
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_BUS_RESET;
        })
        cfg.clk_rst_vif.wait_clks(16);

        csr_wr(.ptr(ral.usbctrl),
               .value((uvm_reg_data_t'(DEV_ADDR) << ral.usbctrl.device_address.get_lsb_pos()) |
                      (uvm_reg_data_t'(1'b1)     << ral.usbctrl.enable.get_lsb_pos())),
               .predict(1'b1));

        // 2. Enable ep for OUT reception, intentionally leaving avoutbuffer empty for Phase 1a
        csr_wr(.ptr(ral.ep_out_enable[0]), .value(32'h1 << ep));
        csr_wr(.ptr(ral.rxenable_out),     .value(32'h1 << ep));

        // 3. Clear pending interrupts and enable IntrLinkOutErr
        csr_wr(.ptr(ral.intr_state),
               .value((32'h1 << IntrLinkOutErr)  |
                      (32'h1 << IntrPktReceived) |
                      (32'h1 << IntrRxCrcErr)    |
                      (32'h1 << IntrRxPidErr)));
        csr_wr(.ptr(ral.intr_enable), .value(32'h1 << IntrLinkOutErr));

        check_link_out_err(1'b0, "Baseline");
        check_out_rollback_invariants(0, 0, 1'b0, "Baseline");

        // =====================================================================
        // Phase 1: Single-Packet Rollback Causes (avbuffer_empty, bad toggle,
        //          invalid CRC16, unexpected token, invalid PID)
        // =====================================================================
        `uvm_info(get_type_name(), "=== Phase 1: Core OUT Rollback Causes ===", UVM_LOW)

        // 1a. avoutbuffer empty -> DUT responds NAK and asserts link_out_err
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        req = usb_transaction::type_id::create("no_av_data0_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA0;
            req.data.size() inside {[1:64]};
        )
        req.want_rsp = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase1a_AvEmpty] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b0, "[Phase1a_AvEmpty] DUT did not respond")
        `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_NAK,
                     $sformatf("[Phase1a_AvEmpty] Expected NAK, got %s", usb_rsp.pid.name()))

        check_link_out_err(1'b1, "Phase1a_AvEmpty");
        check_out_rollback_invariants(0, 0, 1'b0, "Phase1a_AvEmpty");
        clear_and_check_link_out_err("Phase1a_AvEmpty");

        // Supply bufs[0] into avoutbuffer so subsequent error cases are NOT blocked by AV empty
        csr_wr(.ptr(ral.avoutbuffer), .value(bufs[0]));

        // 1b. Bad Data Toggle (send DATA1 when DUT expects DATA0):
        //     Per USB spec, DUT still ACKs (assuming previous ACK was lost) but rolls back
        //     without storing the packet, consuming avoutbuffer, or flipping out_data_toggle.
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        req = usb_transaction::type_id::create("bad_tog_data1_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA1;
            req.data.size() inside {[1:64]};
        )
        req.want_rsp = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase1b_BadToggle] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b0, "[Phase1b_BadToggle] DUT did not respond")
        `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK,
                     $sformatf("[Phase1b_BadToggle] Expected ACK on bad toggle, got %s", usb_rsp.pid.name()))

        check_link_out_err(1'b1, "Phase1b_BadToggle");
        check_out_rollback_invariants(0, 1, 1'b0, "Phase1b_BadToggle");
        clear_and_check_link_out_err("Phase1b_BadToggle");

        // 1c. Invalid CRC16 on DATA0 -> no response, link_out_err=1 (and rx_crc_err=1)
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        req = usb_transaction::type_id::create("bad_crc_data0_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA0;
            req.data.size() inside {[1:64]};
        )
        req.corrupt_crc = 1'b1;
        req.want_rsp    = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase1c_BadCRC16] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                     "[Phase1c_BadCRC16] DUT must not respond to bad-CRC16 DATA0")

        check_link_out_err(1'b1, "Phase1c_BadCRC16");
        begin
            uvm_reg_data_t intr_val;
            csr_rd(.ptr(ral.intr_state), .value(intr_val));
            `DV_CHECK_EQ(intr_val[IntrRxCrcErr], 1'b1,
                         "[Phase1c_BadCRC16] intr_state[IntrRxCrcErr] should also assert")
        end
        check_out_rollback_invariants(0, 1, 1'b0, "Phase1c_BadCRC16");
        clear_and_check_link_out_err("Phase1c_BadCRC16", 32'h1 << IntrRxCrcErr);

        // 1d. Unexpected token in DATA phase (OUT token immediately followed by another OUT token):
        //     Hits StRcvdDataStart -> non_data_packet_received -> rollback_data=1, no response.
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        cfg.clk_rst_vif.wait_clks(8);

        check_link_out_err(1'b1, "Phase1d_UnexpectedToken");
        check_out_rollback_invariants(0, 1, 1'b0, "Phase1d_UnexpectedToken");
        clear_and_check_link_out_err("Phase1d_UnexpectedToken");

        // 1e. Invalid PID in DATA phase -> hits invalid_packet_received -> no response,
        //     link_out_err=1 (and rx_pid_err=1).
        cfg.m_usb20_agent_cfg.allow_invalid_pid = 1'b1;

        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        req = usb_transaction::type_id::create("bad_pid_data0_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA0;
            req.data.size() inside {[1:64]};
        )
        req.corrupt_pid_mask = rand_pid_mask;
        req.want_rsp         = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase1e_BadPID] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                     "[Phase1e_BadPID] DUT must not respond to bad-PID DATA0")

        cfg.m_usb20_agent_cfg.allow_invalid_pid = 1'b0;

        check_link_out_err(1'b1, "Phase1e_BadPID");
        begin
            uvm_reg_data_t intr_val;
            csr_rd(.ptr(ral.intr_state), .value(intr_val));
            `DV_CHECK_EQ(intr_val[IntrRxPidErr], 1'b1,
                         "[Phase1e_BadPID] intr_state[IntrRxPidErr] should also assert")
        end
        check_out_rollback_invariants(0, 1, 1'b0, "Phase1e_BadPID");
        clear_and_check_link_out_err("Phase1e_BadPID", 32'h1 << IntrRxPidErr);

        // =====================================================================
        // Phase 2: RX FIFO Full (7 valid OUT packets + 8th OUT -> NAK + link_out_err)
        // =====================================================================
        `uvm_info(get_type_name(), "=== Phase 2: RX FIFO Full Rollback ===", UVM_LOW)

        exp_toggle = 1'b0;
        for (int unsigned i = 0; i < MAX_OUT_RX_DEPTH; i++) begin
            // bufs[0] is already queued in avoutbuffer from Phase 1; supply bufs[1..6] here
            if (i > 0) begin
                csr_wr(.ptr(ral.avoutbuffer), .value(bufs[i]));
            end

            `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
                kind == usb_transaction::USB_ITEM_NORMAL;
                pid  == usb_transaction::PID_OUT;
                addr == DEV_ADDR;
                endp == ep;
            })
            req = usb_transaction::type_id::create($sformatf("fill_data_%0d", i));
            start_item(req, -1, p_sequencer.usb20_sequencer_h);
            `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
                req.kind == usb_transaction::USB_ITEM_NORMAL;
                req.pid  == (exp_toggle ? usb_transaction::PID_DATA1 : usb_transaction::PID_DATA0);
                req.data.size() inside {[1:64]};
            )
            req.want_rsp = 1'b1;
            finish_item(req);

            get_response(rsp_base);
            `DV_CHECK_FATAL($cast(usb_rsp, rsp_base),
                            $sformatf("[Phase2_Fill_%0d] Failed to cast response", i))
            `DV_CHECK_EQ(usb_rsp.no_response, 1'b0,
                         $sformatf("[Phase2_Fill_%0d] DUT did not respond", i))
            `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK,
                         $sformatf("[Phase2_Fill_%0d] Expected ACK, got %s", i, usb_rsp.pid.name()))

            exp_toggle ^= 1'b1;
            check_link_out_err(1'b0, $sformatf("Phase2_Fill_%0d", i));
            check_out_rollback_invariants(i + 1, 0, exp_toggle, $sformatf("Phase2_Fill_%0d", i));
        end

        // Supply bufs[7] so av_out_depth == 1, isolating RX FIFO full (rx_depth == 7) as the cause
        csr_wr(.ptr(ral.avoutbuffer), .value(bufs[MAX_OUT_RX_DEPTH]));

        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        req = usb_transaction::type_id::create("rx_full_data_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == (exp_toggle ? usb_transaction::PID_DATA1 : usb_transaction::PID_DATA0);
            req.data.size() inside {[1:64]};
        )
        req.want_rsp = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase2_RxFull] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b0, "[Phase2_RxFull] DUT did not respond")
        `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_NAK,
                     $sformatf("[Phase2_RxFull] Expected NAK when RX FIFO full, got %s", usb_rsp.pid.name()))

        check_link_out_err(1'b1, "Phase2_RxFull");
        check_out_rollback_invariants(MAX_OUT_RX_DEPTH, 1, exp_toggle, "Phase2_RxFull");
        clear_and_check_link_out_err("Phase2_RxFull");

        // =====================================================================
        // Phase 3: Drain RX FIFO & Verify Clean Post-Error Recovery
        // =====================================================================
        `uvm_info(get_type_name(), "=== Phase 3: Drain RX FIFO & Recovery ===", UVM_LOW)

        for (int unsigned i = 0; i < MAX_OUT_RX_DEPTH; i++) begin
            uvm_reg_data_t rxfifo_val;
            csr_rd(.ptr(ral.rxfifo), .value(rxfifo_val));
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.buffer, rxfifo_val), bufs[i],
                         $sformatf("[Phase3_Drain_%0d] rxfifo.buffer mismatch", i))
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.ep, rxfifo_val), ep,
                         $sformatf("[Phase3_Drain_%0d] rxfifo.ep mismatch", i))
        end

        csr_wr(.ptr(ral.intr_state), .value(32'h1 << IntrPktReceived));
        check_out_rollback_invariants(0, 1, exp_toggle, "Phase3_AfterDrain");

        // Send valid OUT + DATA using bufs[7] (which was preserved when RX FIFO was full)
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        req = usb_transaction::type_id::create("recovery_data_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == (exp_toggle ? usb_transaction::PID_DATA1 : usb_transaction::PID_DATA0);
            req.data.size() inside {[1:64]};
        )
        req.want_rsp = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase3_Recovery] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b0, "[Phase3_Recovery] DUT did not respond")
        `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK,
                     $sformatf("[Phase3_Recovery] Expected ACK, got %s", usb_rsp.pid.name()))
        check_link_out_err(1'b0, "Phase3_Recovery");

        begin
            uvm_reg_data_t rxfifo_val, tog_val;
            csr_spinwait(.ptr(ral.usbstat.rx_empty), .exp_data(1'b0));
            csr_rd(.ptr(ral.rxfifo),          .value(rxfifo_val));
            csr_rd(.ptr(ral.out_data_toggle), .value(tog_val));

            `DV_CHECK_EQ(get_field_val(ral.rxfifo.buffer, rxfifo_val), bufs[MAX_OUT_RX_DEPTH],
                         "[Phase3_Recovery] rxfifo.buffer should be preserved bufs[7]")
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.ep, rxfifo_val), ep,
                         "[Phase3_Recovery] rxfifo.ep mismatch")
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.size, rxfifo_val), req.data.size(),
                         "[Phase3_Recovery] rxfifo.size mismatch")
            `DV_CHECK_EQ(tog_val[ep], ~exp_toggle,
                         "[Phase3_Recovery] out_data_toggle did not flip after recovery packet")
        end

        // Final cleanup
        csr_wr(.ptr(ral.intr_state),  .value(32'h1 << IntrPktReceived));
        csr_wr(.ptr(ral.intr_enable), .value(32'h0));

        `uvm_info(get_type_name(), "usbdev_link_out_err_vseq PASSED!", UVM_LOW)
    endtask : body

endclass : usbdev_link_out_err_vseq

