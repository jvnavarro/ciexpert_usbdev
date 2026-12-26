// Verify that rx_bitstuff_err asserts whenever a packet arrives with 7
// consecutive '1' bits (bypassing USB bit stuffing), covering all packet
// classes (OUT, SETUP, IN, SOF tokens and DATA0/DATA1 data packets),
// verifying silent-drop invariants and clean post-error recovery.
class usbdev_bitstuff_err_vseq extends usbdev_base_vseq;
    `uvm_object_utils(usbdev_bitstuff_err_vseq)

    // DEV_ADDR = 7'h78 (bits [6:3] = 4'b1111) + EP_BS = 4'h7 (bits [2:0] = 3'b111)
    // produces exactly 7 consecutive '1's across the ADDR/ENDP boundary when
    // bit stuffing is bypassed, while still targeting a valid enabled endpoint.
    localparam bit [6:0]  DEV_ADDR      = 7'h78;
    localparam bit [3:0]  EP_BS         = 4'h7;
    // 11'h5FC = 11'b101_1111_1100 -> LSB first: 0,0, 1,1,1,1,1,1,1, 0,1 (7 ones).
    localparam bit [10:0] BAD_SOF_FRAME = 11'h5FC;

    rand bit [4:0]  out_buf, setup_buf, in_buf;
    rand bit [10:0] good_frame;

    constraint bufs_c  { unique {out_buf, setup_buf, in_buf}; }
    constraint frame_c { !(good_frame inside {11'h0, 11'h1, BAD_SOF_FRAME}); }

    function new(string name = "usbdev_bitstuff_err_vseq");
        super.new(name);
    endfunction

    // Check both intr_state[IntrRxBitstuffErr] and the physical intr_rx_bitstuff_err_o pin.
    virtual task check_rx_bitstuff_err(bit exp_val, string ctx);
        uvm_reg_data_t intr_val;
        csr_rd(.ptr(ral.intr_state), .value(intr_val));
        `DV_CHECK_EQ(intr_val[IntrRxBitstuffErr], exp_val,
                     $sformatf("[%s] intr_state[IntrRxBitstuffErr] mismatch", ctx))
        `DV_CHECK_EQ(cfg.intr_vif.pins[IntrRxBitstuffErr], exp_val,
                     $sformatf("[%s] intr_vif.pins[IntrRxBitstuffErr] mismatch", ctx))
    endtask : check_rx_bitstuff_err

    // Write-1-to-clear IntrRxBitstuffErr and verify both register and pin return to 0.
    virtual task clear_and_check_rx_bitstuff_err(string ctx);
        csr_wr(.ptr(ral.intr_state), .value(32'h1 << IntrRxBitstuffErr));
        cfg.clk_rst_vif.wait_clks(2);
        check_rx_bitstuff_err(1'b0, {ctx, "_Cleared"});
    endtask : clear_and_check_rx_bitstuff_err

    // Verify the DUT silently dropped the bitstuff-violating packet:
    //   1. RX FIFO is still empty and pkt_received did not assert
    //   2. Available OUT and SETUP buffers were NOT consumed (still depth 1)
    //   3. out_data_toggle[EP_BS] did NOT flip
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
        `DV_CHECK_EQ(tog_val[EP_BS], exp_out_toggle,
                     $sformatf("[%s] out_data_toggle[%0d] should remain %0b",
                               ctx, EP_BS, exp_out_toggle))
    endtask : check_rx_silent_drop

    virtual task body();
        usb_transaction   req, usb_rsp;
        uvm_sequence_item rsp_base;

        `DV_CHECK_FATAL(this.randomize(out_buf, setup_buf, in_buf, good_frame),
                        "Failed to randomize test parameters")

        `uvm_info(get_type_name(),
                  $sformatf("Starting usbdev_bitstuff_err_vseq: ep=%0d, out_buf=%0d, setup_buf=%0d, in_buf=%0d, good_frame=0x%03h",
                            EP_BS, out_buf, setup_buf, in_buf, good_frame), UVM_LOW)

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

        // 2. Enable EP_BS for OUT, SETUP, and IN; supply AV buffers and arm IN endpoint
        csr_wr(.ptr(ral.ep_out_enable[0]),  .value(32'h1 << EP_BS));
        csr_wr(.ptr(ral.rxenable_out),      .value(32'h1 << EP_BS));
        csr_wr(.ptr(ral.rxenable_setup[0]), .value(32'h1 << EP_BS));
        csr_wr(.ptr(ral.ep_in_enable[0]),   .value(32'h1 << EP_BS));

        csr_wr(.ptr(ral.avoutbuffer),   .value(out_buf));
        csr_wr(.ptr(ral.avsetupbuffer), .value(setup_buf));

        ral.configin[EP_BS].buffer.set(in_buf);
        ral.configin[EP_BS].size.set(7'd4);
        ral.configin[EP_BS].rdy.set(1'b1);
        csr_update(ral.configin[EP_BS]);

        // 3. Clear pending interrupts and enable IntrRxBitstuffErr
        csr_wr(.ptr(ral.intr_state),
               .value((32'h1 << IntrRxBitstuffErr) | (32'h1 << IntrPktReceived)));
        csr_wr(.ptr(ral.intr_enable), .value(32'h1 << IntrRxBitstuffErr));

        check_rx_bitstuff_err(1'b0, "Baseline");
        check_rx_silent_drop(1'b0, "Baseline");

        // Tell usb20_monitor that host-driven bitstuff violations are intentional
        cfg.m_usb20_agent_cfg.allow_bitstuff_err = 1'b1;

        // =====================================================================
        // Phase 1: Bitstuffing Error on All Token Types (OUT, SETUP, IN, SOF)
        // =====================================================================
        `uvm_info(get_type_name(), "=== Phase 1: Bitstuffing Error on OUT, SETUP, IN, SOF Tokens ===", UVM_LOW)

        // 1a. Bitstuff error on OUT token (7 consecutive '1's across DEV_ADDR/EP_BS)
        req = usb_transaction::type_id::create("bad_bs_out_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_OUT;
            req.addr == DEV_ADDR;
            req.endp == EP_BS;
        )
        req.disable_bitstuffing = 1'b1;
        finish_item(req);
        cfg.clk_rst_vif.wait_clks(8);

        check_rx_bitstuff_err(1'b1, "Phase1a_Bitstuff_OUT");
        check_rx_silent_drop(1'b0, "Phase1a_Bitstuff_OUT");
        clear_and_check_rx_bitstuff_err("Phase1a_Bitstuff_OUT");

        // 1b. Bitstuff error on SETUP token (7 consecutive '1's across DEV_ADDR/EP_BS)
        req = usb_transaction::type_id::create("bad_bs_setup_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_SETUP;
            req.addr == DEV_ADDR;
            req.endp == EP_BS;
        )
        req.disable_bitstuffing = 1'b1;
        finish_item(req);
        cfg.clk_rst_vif.wait_clks(8);

        check_rx_bitstuff_err(1'b1, "Phase1b_Bitstuff_SETUP");
        check_rx_silent_drop(1'b0, "Phase1b_Bitstuff_SETUP");
        clear_and_check_rx_bitstuff_err("Phase1b_Bitstuff_SETUP");

        // 1c. Bitstuff error on IN token -> DUT must NOT transmit DATA0 even though armed
        req = usb_transaction::type_id::create("bad_bs_in_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_IN;
            req.addr == DEV_ADDR;
            req.endp == EP_BS;
        )
        req.disable_bitstuffing = 1'b1;
        req.want_rsp            = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase1c_Bitstuff_IN] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                     "[Phase1c_Bitstuff_IN] DUT must ignore bitstuff-err IN token (no response)")

        check_rx_bitstuff_err(1'b1, "Phase1c_Bitstuff_IN");
        clear_and_check_rx_bitstuff_err("Phase1c_Bitstuff_IN");

        // 1d. Bitstuff error on SOF token (7 consecutive '1's in BAD_SOF_FRAME)
        req = usb_transaction::type_id::create("bad_bs_sof_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind        == usb_transaction::USB_ITEM_NORMAL;
            req.pid         == usb_transaction::PID_SOF;
            req.frame_num   == BAD_SOF_FRAME;
            req.data.size() == 0;
        )
        req.disable_bitstuffing = 1'b1;
        finish_item(req);
        cfg.clk_rst_vif.wait_clks(8);

        check_rx_bitstuff_err(1'b1, "Phase1d_Bitstuff_SOF");
        begin
            uvm_reg_data_t stat_val;
            csr_rd(.ptr(ral.usbstat), .value(stat_val));
            `DV_CHECK_NE(get_field_val(ral.usbstat.frame, stat_val), BAD_SOF_FRAME,
                         "[Phase1d_Bitstuff_SOF] usbstat.frame must not latch bitstuff-corrupted SOF")
        end
        clear_and_check_rx_bitstuff_err("Phase1d_Bitstuff_SOF");

        // =====================================================================
        // Phase 2: Bitstuffing Error on DATA0 & DATA1 + Clean Recovery
        // =====================================================================
        `uvm_info(get_type_name(), "=== Phase 2: Bitstuffing Error on DATA0 & DATA1 + Recovery ===", UVM_LOW)

        // 2a. Valid OUT token (bit-stuffed) + Bad-bitstuff DATA0 ({8'hF0, 8'h07} = 7 ones)
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == EP_BS;
        })
        req = usb_transaction::type_id::create("bad_bs_data0_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA0;
            req.data.size() == 2;
        )
        req.data[0]             = 8'hF0; // MSB 4 bits = 4'b1111
        req.data[1]             = 8'h07; // LSB 3 bits = 3'b111 -> 7 consecutive '1's
        req.disable_bitstuffing = 1'b1;
        req.want_rsp            = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase2a_Bitstuff_DATA0] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                     "[Phase2a_Bitstuff_DATA0] DUT must not ACK a bitstuff-err DATA0 packet")

        check_rx_bitstuff_err(1'b1, "Phase2a_Bitstuff_DATA0");
        check_rx_silent_drop(1'b0, "Phase2a_Bitstuff_DATA0");
        clear_and_check_rx_bitstuff_err("Phase2a_Bitstuff_DATA0");

        // 2b. Recovery: Valid OUT + Valid DATA0 (with bit stuffing re-enabled!) -> must ACK
        cfg.m_usb20_agent_cfg.allow_bitstuff_err = 1'b0;

        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == EP_BS;
        })
        req = usb_transaction::type_id::create("good_data0_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA0;
            req.data.size() inside {[2:64]};
        )
        // Include the same 7-ones byte pattern WITH bit stuffing enabled to confirm
        // valid unstuffing passes cleanly with rx_bitstuff_err == 0.
        req.data[0]             = 8'hF0;
        req.data[1]             = 8'h07;
        req.disable_bitstuffing = 1'b0;
        req.want_rsp            = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase2b_GoodDATA0] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b0, "[Phase2b_GoodDATA0] DUT did not respond to valid DATA0")
        `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK,
                     $sformatf("[Phase2b_GoodDATA0] Expected ACK, got %s", usb_rsp.pid.name()))
        check_rx_bitstuff_err(1'b0, "Phase2b_GoodDATA0");

        begin
            uvm_reg_data_t rxfifo_val, tog_val;
            csr_spinwait(.ptr(ral.usbstat.rx_empty), .exp_data(1'b0));
            csr_rd(.ptr(ral.rxfifo),          .value(rxfifo_val));
            csr_rd(.ptr(ral.out_data_toggle), .value(tog_val));

            `DV_CHECK_EQ(get_field_val(ral.rxfifo.buffer, rxfifo_val), out_buf,
                         "[Phase2b_GoodDATA0] rxfifo.buffer mismatch")
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.ep, rxfifo_val), EP_BS,
                         "[Phase2b_GoodDATA0] rxfifo.ep mismatch")
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.size, rxfifo_val), req.data.size(),
                         "[Phase2b_GoodDATA0] rxfifo.size mismatch")
            `DV_CHECK_EQ(tog_val[EP_BS], 1'b1,
                         "[Phase2b_GoodDATA0] out_data_toggle should flip to 1 after valid DATA0")
        end

        // Clear pkt_received and return out_buf to avoutbuffer for DATA1 testing
        csr_wr(.ptr(ral.intr_state),  .value(32'h1 << IntrPktReceived));
        csr_wr(.ptr(ral.avoutbuffer), .value(out_buf));

        // 2c. Valid OUT token + Bad-bitstuff DATA1 -> no ACK, toggle stays 1
        cfg.m_usb20_agent_cfg.allow_bitstuff_err = 1'b1;

        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == EP_BS;
        })
        req = usb_transaction::type_id::create("bad_bs_data1_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA1;
            req.data.size() == 2;
        )
        req.data[0]             = 8'hF0;
        req.data[1]             = 8'h07;
        req.disable_bitstuffing = 1'b1;
        req.want_rsp            = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase2c_Bitstuff_DATA1] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b1,
                     "[Phase2c_Bitstuff_DATA1] DUT must not ACK a bitstuff-err DATA1 packet")

        check_rx_bitstuff_err(1'b1, "Phase2c_Bitstuff_DATA1");
        check_rx_silent_drop(1'b1, "Phase2c_Bitstuff_DATA1");
        clear_and_check_rx_bitstuff_err("Phase2c_Bitstuff_DATA1");

        // 2d. Recovery: Valid OUT + Valid DATA1 -> must ACK and flip toggle back to 0
        cfg.m_usb20_agent_cfg.allow_bitstuff_err = 1'b0;

        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_NORMAL;
            pid  == usb_transaction::PID_OUT;
            addr == DEV_ADDR;
            endp == EP_BS;
        })
        req = usb_transaction::type_id::create("good_data1_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind == usb_transaction::USB_ITEM_NORMAL;
            req.pid  == usb_transaction::PID_DATA1;
            req.data.size() inside {[1:64]};
        )
        req.disable_bitstuffing = 1'b0;
        req.want_rsp            = 1'b1;
        finish_item(req);

        get_response(rsp_base);
        `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "[Phase2d_GoodDATA1] Failed to cast response")
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b0, "[Phase2d_GoodDATA1] DUT did not respond to valid DATA1")
        `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK,
                     $sformatf("[Phase2d_GoodDATA1] Expected ACK, got %s", usb_rsp.pid.name()))
        check_rx_bitstuff_err(1'b0, "Phase2d_GoodDATA1");

        begin
            uvm_reg_data_t rxfifo_val, tog_val;
            csr_spinwait(.ptr(ral.usbstat.rx_empty), .exp_data(1'b0));
            csr_rd(.ptr(ral.rxfifo),          .value(rxfifo_val));
            csr_rd(.ptr(ral.out_data_toggle), .value(tog_val));

            `DV_CHECK_EQ(get_field_val(ral.rxfifo.buffer, rxfifo_val), out_buf,
                         "[Phase2d_GoodDATA1] rxfifo.buffer mismatch")
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.ep, rxfifo_val), EP_BS,
                         "[Phase2d_GoodDATA1] rxfifo.ep mismatch")
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.size, rxfifo_val), req.data.size(),
                         "[Phase2d_GoodDATA1] rxfifo.size mismatch")
            `DV_CHECK_EQ(tog_val[EP_BS], 1'b0,
                         "[Phase2d_GoodDATA1] out_data_toggle should flip back to 0 after valid DATA1")
        end

        // 2e. Recovery: Valid SOF -> must latch good_frame and move to LinkActive
        req = usb_transaction::type_id::create("good_sof_req");
        start_item(req, -1, p_sequencer.usb20_sequencer_h);
        `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
            req.kind        == usb_transaction::USB_ITEM_NORMAL;
            req.pid         == usb_transaction::PID_SOF;
            req.frame_num   == good_frame;
            req.data.size() == 0;
        )
        req.disable_bitstuffing = 1'b0;
        finish_item(req);
        cfg.clk_rst_vif.wait_clks(8);

        check_rx_bitstuff_err(1'b0, "Phase2e_GoodSOF");
        begin
            uvm_reg_data_t stat_val;
            csr_rd(.ptr(ral.usbstat), .value(stat_val));
            `DV_CHECK_EQ(get_field_val(ral.usbstat.frame, stat_val), good_frame,
                         "[Phase2e_GoodSOF] usbstat.frame did not latch valid SOF")
            `DV_CHECK_EQ(get_field_val(ral.usbstat.link_state, stat_val), LinkActive,
                         "[Phase2e_GoodSOF] link_state should move to LinkActive on valid SOF")
        end

        // Final cleanup
        csr_wr(.ptr(ral.intr_state),  .value(32'h1 << IntrPktReceived));
        csr_wr(.ptr(ral.intr_enable), .value(32'h0));

        `uvm_info(get_type_name(), "usbdev_bitstuff_err_vseq PASSED!", UVM_LOW)
    endtask : body

endclass : usbdev_bitstuff_err_vseq

