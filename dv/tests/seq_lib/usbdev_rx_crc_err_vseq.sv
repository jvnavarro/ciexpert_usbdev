// Verify that rx_crc_err asserts on corrupted CRC5 (SOF, OUT, SETUP, IN tokens)
// and corrupted CRC16 (DATA0, DATA1, and 0-byte ZLP packets), that the DUT
// silently drops invalid packets without corrupting FIFOs/buffers/toggles/frame,
// and that subsequent valid packets recover cleanly.
class usbdev_rx_crc_err_vseq extends usbdev_base_vseq;
    `uvm_object_utils(usbdev_rx_crc_err_vseq)

    localparam bit [6:0] DEV_ADDR = 7'h12;

    rand bit [3:0]  ep;
    rand bit [4:0]  out_buf, setup_buf, in_buf;
    rand bit [10:0] test_frame;

    constraint ep_c    { ep inside {[0:11]}; }
    constraint bufs_c  { unique {out_buf, setup_buf, in_buf}; }
    constraint frame_c { !(test_frame inside {11'h0, 11'h1}); }

    function new(string name = "usbdev_rx_crc_err_vseq");
        super.new(name);
    endfunction

    // Check both intr_state[IntrRxCrcErr] and the physical intr_rx_crc_err_o pin.
    virtual task check_rx_crc_err(bit exp_val, string ctx);
        uvm_reg_data_t intr_val;
        csr_rd(.ptr(ral.intr_state), .value(intr_val));
        `DV_CHECK_EQ(intr_val[IntrRxCrcErr], exp_val,
                     $sformatf("[%s] intr_state[IntrRxCrcErr] mismatch", ctx))
        `DV_CHECK_EQ(cfg.intr_vif.pins[IntrRxCrcErr], exp_val,
                     $sformatf("[%s] intr_vif.pins[IntrRxCrcErr] mismatch", ctx))
    endtask : check_rx_crc_err

    // Write-1-to-clear IntrRxCrcErr and verify both register and pin return to 0.
    virtual task clear_and_check_rx_crc_err(string ctx);
        csr_wr(.ptr(ral.intr_state), .value(32'h1 << IntrRxCrcErr));
        cfg.clk_rst_vif.wait_clks(2);
        check_rx_crc_err(1'b0, {ctx, "_Cleared"});
    endtask : clear_and_check_rx_crc_err

    // Verify the DUT silently dropped a corrupted packet:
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
                     $sformatf("[%s] av_out_depth should remain 1 (buffer not consumed)", ctx))
        `DV_CHECK_EQ(get_field_val(ral.usbstat.av_setup_depth, stat_val), 1,
                     $sformatf("[%s] av_setup_depth should remain 1 (buffer not consumed)", ctx))
        `DV_CHECK_EQ(tog_val[ep], exp_out_toggle,
                     $sformatf("[%s] out_data_toggle[%0d] should remain %0b",
                               ctx, ep, exp_out_toggle))
    endtask : check_rx_silent_drop

        virtual task body();
        usb_transaction   req, usb_rsp;
        uvm_sequence_item rsp_base;

        `DV_CHECK_FATAL(this.randomize(ep, out_buf, setup_buf, in_buf, test_frame),
                        "Failed to randomize test parameters")

        `uvm_info(get_type_name(),
                  $sformatf("Starting usbdev_rx_crc_err_vseq: ep=%0d, out_buf=%0d, setup_buf=%0d, in_buf=%0d, frame=0x%03h",
                            ep, out_buf, setup_buf, in_buf, test_frame), UVM_LOW)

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

        // 3. Clear pending interrupts and enable IntrRxCrcErr
        csr_wr(.ptr(ral.intr_state),
               .value((32'h1 << IntrRxCrcErr) | (32'h1 << IntrPktReceived)));
        csr_wr(.ptr(ral.intr_enable), .value(32'h1 << IntrRxCrcErr));

        check_rx_crc_err(1'b0, "Baseline");
        check_rx_silent_drop(1'b0, "Baseline");

        // Phase 1: Corrupted CRC5 on All Token Types (SOF, OUT, SETUP, IN)
        `uvm_info(get_type_name(), "=== Phase 1: Corrupted CRC5 on SOF, OUT, SETUP, IN ===", UVM_LOW)

        // 1a. Corrupted SOF token (CRC5)
        req = usb_transaction::type_id::create("bad_sof_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind      == usb_transaction::USB_ITEM_NORMAL;
            req.pid       == usb_transaction::PID_SOF;
            req.frame_num == test_frame;
            req.data.size() == 0;
        )
        req.corrupt_crc = 1'b1;
        finish_item(req);
        cfg.clk_rst_vif.wait_clks(8);

        check_rx_crc_err(1'b1, "Phase1a_BadCRC5_SOF");
        begin
            uvm_reg_data_t stat_val;
            csr_rd(.ptr(ral.usbstat), .value(stat_val));
            // Per usbdev_usbif.sv: on bad-CRC5 SOF, sof_valid=0 (corrupted frame_index_raw
            // is rejected) while sof_detected=1 increments frame_q locally (0 -> 1) and
            // moves link_state to LinkActive.
            `DV_CHECK_EQ(get_field_val(ral.usbstat.frame, stat_val), 11'h1,
                         "[Phase1a_BadCRC5_SOF] usbstat.frame should increment locally (0->1), not latch corrupted test_frame")
            `DV_CHECK_EQ(get_field_val(ral.usbstat.link_state, stat_val), LinkActive,
                         "[Phase1a_BadCRC5_SOF] link_state should move to LinkActive on SOF PID")
        end
        clear_and_check_rx_crc_err("Phase1a_BadCRC5_SOF");

        // 1b. Corrupted OUT token (CRC5)
        req = usb_transaction::type_id::create("bad_out_tok_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_OUT;
            req.addr == DEV_ADDR;
            req.endp == ep;
        )
        req.corrupt_crc = 1'b1;
        finish_item(req);
        cfg.clk_rst_vif.wait_clks(8);

        check_rx_crc_err(1'b1, "Phase1b_BadCRC5_OUT");
        check_rx_silent_drop(1'b0, "Phase1b_BadCRC5_OUT");
        clear_and_check_rx_crc_err("Phase1b_BadCRC5_OUT");

        // 1c. Corrupted SETUP token (CRC5)
        req = usb_transaction::type_id::create("bad_setup_tok_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_SETUP;
            req.addr == DEV_ADDR;
            req.endp == ep;
        )
        req.corrupt_crc = 1'b1;
        finish_item(req);
        cfg.clk_rst_vif.wait_clks(8);

        check_rx_crc_err(1'b1, "Phase1c_BadCRC5_SETUP");
        check_rx_silent_drop(1'b0, "Phase1c_BadCRC5_SETUP");
        clear_and_check_rx_crc_err("Phase1c_BadCRC5_SETUP");

        // 1d. Corrupted IN token (CRC5) -> DUT must NOT respond with DATA0 even though armed
        req = usb_transaction::type_id::create("bad_in_tok_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_IN;
            req.addr == DEV_ADDR;
            req.endp == ep;
        )
        req.corrupt_crc = 1'b1;
        req.want_rsp    = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase1d_BadCRC5_IN] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                     "[Phase1d_BadCRC5_IN] DUT should ignore bad-CRC5 IN token (no response)")

        check_rx_crc_err(1'b1, "Phase1d_BadCRC5_IN");
        clear_and_check_rx_crc_err("Phase1d_BadCRC5_IN");

        // Phase 2: Corrupted CRC16 on DATA0 (1-64B & ZLP) + Valid DATA0 Recovery
        `uvm_info(get_type_name(), "=== Phase 2: Corrupted CRC16 on DATA0 & Recovery ===", UVM_LOW)

        // 2a. Valid OUT token + Corrupted DATA0 (random 1..64 bytes)
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        req = usb_transaction::type_id::create("bad_data0_req");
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
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase2a_BadCRC16_DATA0] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                     "[Phase2a_BadCRC16_DATA0] DUT must not ACK a bad-CRC16 DATA0 packet")

        check_rx_crc_err(1'b1, "Phase2a_BadCRC16_DATA0");
        check_rx_silent_drop(1'b0, "Phase2a_BadCRC16_DATA0");
        clear_and_check_rx_crc_err("Phase2a_BadCRC16_DATA0");

        // 2b. Valid OUT token + Corrupted DATA0 ZLP (0 bytes)
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        req = usb_transaction::type_id::create("bad_zlp_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA0;
            req.data.size() == 0;
        )
        req.corrupt_crc = 1'b1;
        req.want_rsp    = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase2b_BadCRC16_ZLP] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                     "[Phase2b_BadCRC16_ZLP] DUT must not ACK a bad-CRC16 ZLP packet")

        check_rx_crc_err(1'b1, "Phase2b_BadCRC16_ZLP");
        check_rx_silent_drop(1'b0, "Phase2b_BadCRC16_ZLP");
        clear_and_check_rx_crc_err("Phase2b_BadCRC16_ZLP");

        // 2c. Valid OUT + Valid DATA0 -> must ACK cleanly with rx_crc_err == 0 and flip toggle to 1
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
        req.corrupt_crc = 1'b0;
        req.want_rsp    = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase2c_GoodDATA0] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b0, "[Phase2c_GoodDATA0] DUT did not respond to valid DATA0")
        `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK,
                     $sformatf("[Phase2c_GoodDATA0] Expected ACK, got %s", usb_rsp.pid.name()))
        check_rx_crc_err(1'b0, "Phase2c_GoodDATA0");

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

        // Clear pkt_received and return out_buf to avoutbuffer for Phase 3 (DATA1)
        csr_wr(.ptr(ral.intr_state),  .value(32'h1 << IntrPktReceived));
        csr_wr(.ptr(ral.avoutbuffer), .value(out_buf));
        
        // Phase 3: Corrupted CRC16 on DATA1 + Valid DATA1 & Valid SOF Recovery
        `uvm_info(get_type_name(), "=== Phase 3: Corrupted CRC16 on DATA1 & Final Recovery ===", UVM_LOW)

        // 3a. Valid OUT token + Corrupted DATA1 (random 1..64 bytes)
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        req = usb_transaction::type_id::create("bad_data1_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA1;
            req.data.size() inside {[1:64]};
        )
        req.corrupt_crc = 1'b1;
        req.want_rsp    = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase3a_BadCRC16_DATA1] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                     "[Phase3a_BadCRC16_DATA1] DUT must not ACK a bad-CRC16 DATA1 packet")

        check_rx_crc_err(1'b1, "Phase3a_BadCRC16_DATA1");
        check_rx_silent_drop(1'b1, "Phase3a_BadCRC16_DATA1");
        clear_and_check_rx_crc_err("Phase3a_BadCRC16_DATA1");

        // 3b. Valid OUT + Valid DATA1 -> must ACK cleanly with rx_crc_err == 0 and flip toggle to 0
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == ep;
        })
        req = usb_transaction::type_id::create("good_data1_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA1;
            req.data.size() inside {[1:64]};
        )
        req.corrupt_crc = 1'b0;
        req.want_rsp    = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase3b_GoodDATA1] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b0, "[Phase3b_GoodDATA1] DUT did not respond to valid DATA1")
        `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK,
                     $sformatf("[Phase3b_GoodDATA1] Expected ACK, got %s", usb_rsp.pid.name()))
        check_rx_crc_err(1'b0, "Phase3b_GoodDATA1");

        begin
            uvm_reg_data_t rxfifo_val, tog_val;
            csr_spinwait(.ptr(ral.usbstat.rx_empty), .exp_data(1'b0));
            csr_rd(.ptr(ral.rxfifo),          .value(rxfifo_val));
            csr_rd(.ptr(ral.out_data_toggle), .value(tog_val));

            `DV_CHECK_EQ(get_field_val(ral.rxfifo.buffer, rxfifo_val), out_buf,
                         "[Phase3b_GoodDATA1] rxfifo.buffer mismatch")
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.ep, rxfifo_val), ep,
                         "[Phase3b_GoodDATA1] rxfifo.ep mismatch")
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.size, rxfifo_val), req.data.size(),
                         "[Phase3b_GoodDATA1] rxfifo.size mismatch")
            `DV_CHECK_EQ(tog_val[ep], 1'b0,
                         "[Phase3b_GoodDATA1] out_data_toggle should flip back to 0 after valid DATA1")
        end

        // 3c. Valid SOF -> must latch test_frame and move to LinkActive with rx_crc_err == 0
        req = usb_transaction::type_id::create("good_sof_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind        == usb_transaction::USB_ITEM_NORMAL;
            req.pid         == usb_transaction::PID_SOF;
            req.frame_num   == test_frame;
            req.data.size() == 0;
        )
        req.corrupt_crc = 1'b0;
        finish_item(req);
        cfg.clk_rst_vif.wait_clks(8);

        check_rx_crc_err(1'b0, "Phase3c_GoodSOF");
        begin
            uvm_reg_data_t stat_val;
            csr_rd(.ptr(ral.usbstat), .value(stat_val));
            `DV_CHECK_EQ(get_field_val(ral.usbstat.frame, stat_val), test_frame,
                         "[Phase3c_GoodSOF] usbstat.frame did not latch valid SOF")
            `DV_CHECK_EQ(get_field_val(ral.usbstat.link_state, stat_val), LinkActive,
                         "[Phase3c_GoodSOF] link_state should move to LinkActive on valid SOF")
        end

        // Final cleanup
        csr_wr(.ptr(ral.intr_state),  .value(32'h1 << IntrPktReceived));
        csr_wr(.ptr(ral.intr_enable), .value(32'h0));

        `uvm_info(get_type_name(), "usbdev_rx_crc_err_vseq PASSED!", UVM_LOW)
    endtask : body

endclass : usbdev_rx_crc_err_vseq