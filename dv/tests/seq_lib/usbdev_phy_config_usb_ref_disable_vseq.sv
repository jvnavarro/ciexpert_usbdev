class usbdev_phy_config_usb_ref_disable_vseq extends usbdev_base_vseq;

    `uvm_object_utils(usbdev_phy_config_usb_ref_disable_vseq)
    
    // Virtual interface handle to observe usb_ref_val_o and usb_ref_pulse_o directly
    virtual usb20_if vif;

    // Randomized test parameters
    rand bit [3:0]    ep;
    rand bit [4:0]    out_buf;
    rand bit [10:0]   start_frame;
    rand int unsigned num_sofs_enabled;
    rand int unsigned num_sofs_disabled;
    rand int unsigned num_sofs_reenabled;

    constraint ep_c {
        ep inside {[0:11]};
    }

    constraint sof_counts_c {
        num_sofs_enabled    inside {[3:6]};
        num_sofs_disabled   inside {[3:6]};
        num_sofs_reenabled  inside {[2:4]};
    }

    constraint start_frame_c {
        start_frame != 11'd0;
    }

    function new(string name = "usbdev_phy_config_usb_ref_disable_vseq");
        super.new(name);
    endfunction

    // Bring the DUT up cleanly, 
    // configure PHY + OUT endpoint, and issue a 
    // USB Bus Reset
    virtual task enable_ep_out_reception();
        csr_wr(.ptr(ral.ep_out_enable[0]), .value(1'b1 << ep));
        csr_wr(.ptr(ral.rxenable_out),     .value(1'b1 << ep));
        csr_wr(.ptr(ral.avoutbuffer),      .value(out_buf));
    endtask : enable_ep_out_reception
    
    // Send one SOF packet and verify:
    // - usb_ref_pulse_o: 1 single-cycle pulse when enabled, 0 pulses when disabled
    // - usb_ref_val_o:   1 when enabled, 0 when disabled
    // - usbstat.frame, intr_state.frame, link_state: always updated
    virtual task send_sof_and_check_ref(bit [10:0] frame_num, bit ref_disabled);
        usb_transaction sof_req;
        bit             done            = 1'b0;
        int unsigned    pulse_count     = 0;
        int unsigned    consec_high     = 0;
        int unsigned    max_pulse_width = 0;

        // Clear frame interrupt (W1C) so we can verify this SOF sets it again
        csr_wr(.ptr(ral.intr_state.frame), .value(1'b1));

        fork
            begin
                // Thread 1: Drive the SOF packet and allow EOP/RX pipeline to settle
                `uvm_do_on_with(sof_req, p_sequencer.usb20_sequencer_h, {
                    kind      == usb_transaction::USB_ITEM_NORMAL;
                    pid       == usb_transaction::PID_SOF;
                    frame_num == local::frame_num;
                })
                repeat (20) @(posedge vif.clk_i);
                done = 1'b1;
            end
            begin
                // Thread 2: Sample usb_ref_pulse_o and usb_ref_val_o on 
                // every 48 MHz clock edge
                while (!done) begin
                    @(posedge vif.clk_i);
                    if (vif.usb_ref_pulse_o === 1'b1) 
                    begin
                        if (consec_high == 0) 
                        begin
                            pulse_count++;
                        end
                        consec_high++;
                        if (consec_high > max_pulse_width) 
                        begin
                            max_pulse_width = consec_high;
                        end

                    end 
                    else 
                    begin
                        consec_high = 0;
                    end
                    if (ref_disabled) 
                    begin
                        `DV_CHECK_EQ(vif.usb_ref_pulse_o, 1'b0,
                        "usb_ref_pulse_o pulsed while usb_ref_disable=1")
                        `DV_CHECK_EQ(vif.usb_ref_val_o, 1'b0,
                        "usb_ref_val_o asserted while usb_ref_disable=1")
                    end
                    
                end
            end
        join
        
        // Post-SOF checks on reference outputs
        // While disabled, neither pulse nor valid may EVER assert on any cycle
        if (!ref_disabled) 
        begin
            `DV_CHECK_EQ(pulse_count, 1,
            $sformatf("Expected exactly 1 usb_ref_pulse_o for SOF frame %0d", frame_num))
            `DV_CHECK_EQ(max_pulse_width, 1,
            $sformatf("Expected 1-cycle usb_ref_pulse_o width, got %0d", max_pulse_width))
            `DV_CHECK_EQ(vif.usb_ref_val_o, 1'b1,
            "Expected usb_ref_val_o == 1 after SOF when enabled")
        end 
        else 
        begin
            `DV_CHECK_EQ(pulse_count, 0,
            $sformatf("Expected 0 usb_ref_pulse_o while disabled (frame %0d)", frame_num))
            `DV_CHECK_EQ(vif.usb_ref_val_o, 1'b0,
            "Expected usb_ref_val_o == 0 after SOF when disabled")
        end

        // Internal SOF decoding must work regardless of usb_ref_disable
        csr_rd_check(.ptr(ral.usbstat.frame),      .compare_value(frame_num));
        csr_rd_check(.ptr(ral.intr_state.frame),   .compare_value(1'b1));
        csr_rd_check(.ptr(ral.usbstat.link_state), .compare_value(LinkActive));
    endtask: send_sof_and_check_ref

    // Send a normal OUT + DATA0 transaction while usb_ref_disable == 1
    // and verify the DUT still ACKs it, populates rxfifo, and keeps ref outputs at 0.
    virtual task send_out_and_check_ack();
        usb_transaction   token_req;
        usb_transaction   data_req;
        usb_transaction   usb_rsp;
        uvm_sequence_item rsp_base;
        uvm_reg_data_t    rxfifo_val;

        // 1. Send OUT token (address is 0 after Bus Reset)
        `uvm_do_on_with(token_req, p_sequencer.usb20_sequencer_h, {
        kind        == usb_transaction::USB_ITEM_NORMAL;
        pid         == usb_transaction::PID_OUT;
        addr        == 7'h00;
        endp        == ep;
        dir_in      == 1'b0;
        data.size() == 0;
        })

        // 2. Send DATA0 with a randomized payload and wait for DUT handshake
        data_req = usb_transaction::type_id::create("data_req");
        start_item(data_req, -1, p_sequencer.usb20_sequencer_h);
        if (!data_req.randomize() with {
            kind   == usb_transaction::USB_ITEM_NORMAL;
            pid    == usb_transaction::PID_DATA0;
            dir_in == 1'b0;
            data.size() inside {[1:64]};
            }) begin
        `uvm_fatal(get_type_name(), "DATA0 randomization failed")
        end
        data_req.want_rsp = 1'b1;
        finish_item(data_req);

        // 3. Check that the DUT responded with ACK
        get_response(rsp_base);
        if (!$cast(usb_rsp, rsp_base)) begin
        `uvm_fatal(get_type_name(), "Invalid USB response type")
        end
        `DV_CHECK_EQ(usb_rsp.no_response, 1'b0, "DUT did not respond to OUT DATA0")
        `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK, "Expected ACK from DUT")

        // 4. Verify pkt_received interrupt and rxfifo metadata
        csr_spinwait(.ptr(ral.intr_state.pkt_received), .exp_data(1'b1));
        csr_rd(.ptr(ral.rxfifo), .value(rxfifo_val));
        `DV_CHECK_EQ(get_field_val(ral.rxfifo.buffer, rxfifo_val), out_buf, "rxfifo.buffer")
        `DV_CHECK_EQ(get_field_val(ral.rxfifo.ep,     rxfifo_val), ep,      "rxfifo.ep")
        `DV_CHECK_EQ(get_field_val(ral.rxfifo.setup,  rxfifo_val), 1'b0,    "rxfifo.setup")

        // Clear pkt_received (W1C)
        csr_wr(.ptr(ral.intr_state.pkt_received), .value(1'b1));

        // 5. Confirm reference outputs stayed quiet during/after normal traffic
        `DV_CHECK_EQ(vif.usb_ref_val_o,   1'b0, "usb_ref_val_o must stay 0 after OUT traffic")
        `DV_CHECK_EQ(vif.usb_ref_pulse_o, 1'b0, "usb_ref_pulse_o must stay 0 after OUT traffic")
    endtask : send_out_and_check_ack


    virtual task connect_and_reset();
        usb_transaction reset_req;

        // 1. Grab the usb20_if virtual interface published by tb.sv
        if (!uvm_config_db#(virtual usb20_if)::get(null, "*", "vif", vif)) begin
            `uvm_fatal(get_type_name(), "Failed to get 'vif' (usb20_if) from uvm_config_db")
        end

        // 2. Disconnect controller before changing PHY configuration
        csr_wr(.ptr(ral.usbctrl.enable), .value(1'b0));

        // 3. Configure PHY: single-ended RX, normal pin orientation, 
        // reference signals ENABLED (0)
        ral.phy_config.use_diff_rcvr.set(1'b0);
        ral.phy_config.pinflip.set(1'b0);
        ral.phy_config.usb_ref_disable.set(1'b0);
        csr_wr(.ptr(ral.phy_config), .value(ral.phy_config.get()));
        cfg.m_usb20_agent_cfg.pinflip = 1'b0;   

        // 4. Enable endpoint 'ep' for OUT reception (used in Phase 2 / Option C)
        enable_ep_out_reception();

        // Clear frame interrupt before starting
        csr_wr(.ptr(ral.intr_state.frame), .value(1'b1));

        // 6. Connect the device (enable pull-up and protocol engine)
        csr_wr(.ptr(ral.usbctrl.enable), .value(1'b1));

        // 7. Wait until DUT drives D+ pullup high
        do begin
            cfg.clk_rst_vif.wait_clks(1);
        end while (vif.usb_dp_pullup_en_o !== 1'b1);

        // 8. Host sends USB Bus Reset -> DUT transitions to LinkActiveNoSOF
        `uvm_do_on_with(reset_req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_BUS_RESET;
        })
        csr_spinwait(.ptr(ral.usbstat.link_state), .exp_data(LinkActiveNoSOF));
    endtask : connect_and_reset

    virtual task body();
        bit [10:0] cur_frame;
        cur_frame = start_frame;

        // Bring DUT up, configure PHY/endpoint, and issue USB Bus Reset
        connect_and_reset();

        // Pre-SOF sanity check: no SOF received yet -> both ref outputs must be 0
        `DV_CHECK_EQ(vif.usb_ref_val_o,   1'b0, "usb_ref_val_o must be 0 before first SOF")
        `DV_CHECK_EQ(vif.usb_ref_pulse_o, 1'b0, "usb_ref_pulse_o must be 0 before first SOF")

        // Phase 1 (): Reference generation ENABLED (usb_ref_disable = 0)
        `uvm_info(get_type_name(),
                $sformatf("Phase 1: Sending %0d SOFs with usb_ref_disable=0 (start_frame=%0d)",
                            num_sofs_enabled, cur_frame), UVM_LOW)
        for (int i = 0; i < num_sofs_enabled; i++) begin
        send_sof_and_check_ref(cur_frame, /*ref_disabled=*/ 1'b0);
        cur_frame = cur_frame + 11'd1;

        // Between SOFs, usb_ref_val_o must remain asserted and pulse must stay 0
        cfg.clk_rst_vif.wait_clks(20);
        `DV_CHECK_EQ(vif.usb_ref_val_o,   1'b1, "usb_ref_val_o dropped unexpectedly between SOFs")
        `DV_CHECK_EQ(vif.usb_ref_pulse_o, 1'b0, "Unexpected usb_ref_pulse_o between SOFs")
        end

        // Phase 2: Disable reference generation (usb_ref_disable = 1)
        `uvm_info(get_type_name(),
                $sformatf("Phase 2: Setting usb_ref_disable=1 and sending %0d SOFs + OUT traffic",
                            num_sofs_disabled), UVM_LOW)
        ral.phy_config.usb_ref_disable.set(1'b1);
        csr_wr(.ptr(ral.phy_config), .value(ral.phy_config.get()));
        csr_rd_check(.ptr(ral.phy_config.usb_ref_disable), .compare_value(1'b1));

        // usb_ref_val_o is registered, so allow a couple clocks for it to deassert
        cfg.clk_rst_vif.wait_clks(2);
        `DV_CHECK_EQ(vif.usb_ref_val_o,   1'b0, "usb_ref_val_o did not deassert after usb_ref_disable=1")
        `DV_CHECK_EQ(vif.usb_ref_pulse_o, 1'b0, "usb_ref_pulse_o must be 0 after usb_ref_disable=1")

        for (int i = 0; i < num_sofs_disabled; i++) begin
        send_sof_and_check_ref(cur_frame, /*ref_disabled=*/ 1'b1);
        cur_frame = cur_frame + 11'd1;

        // Interleave a normal OUT + DATA0 packet while disabled
        if (i == 1) begin
            send_out_and_check_ack();
        end
        end

        // Phase 3: Re-enable reference generation (usb_ref_disable = 0)
        `uvm_info(get_type_name(),
                $sformatf("Phase 3: Clearing usb_ref_disable=0 and sending %0d recovery SOFs",
                            num_sofs_reenabled), UVM_LOW)
        ral.phy_config.usb_ref_disable.set(1'b0);
        csr_wr(.ptr(ral.phy_config), .value(ral.phy_config.get()));
        csr_rd_check(.ptr(ral.phy_config.usb_ref_disable), .compare_value(1'b0));

        // Critical Option B check: usb_ref_val_o must stay 0 until a NEW SOF arrives
        cfg.clk_rst_vif.wait_clks(10);
        `DV_CHECK_EQ(vif.usb_ref_val_o,   1'b0,
                    "usb_ref_val_o spuriously re-asserted before next SOF after re-enable")
        `DV_CHECK_EQ(vif.usb_ref_pulse_o, 1'b0,
                    "usb_ref_pulse_o spuriously pulsed after re-enable")

        for (int i = 0; i < num_sofs_reenabled; i++) begin
        send_sof_and_check_ref(cur_frame, /*ref_disabled=*/ 1'b0);
        cur_frame = cur_frame + 11'd1;
        end

        `uvm_info(get_type_name(), "phy_config_usb_ref_disable test completed successfully!", UVM_LOW)
    endtask : body
endclass : usbdev_phy_config_usb_ref_disable_vseq

