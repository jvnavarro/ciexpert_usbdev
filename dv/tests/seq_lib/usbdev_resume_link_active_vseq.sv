// Verify that the DUT moves from LinkPowered to LinkResuming when
// usbctrl.resume_link_active is set during USB Resume Signaling, then
// transitions to LinkActiveNoSOF with IntrLinkResume asserted
class usbdev_resume_link_active_vseq extends usbdev_base_vseq;

    `uvm_object_utils(usbdev_resume_link_active_vseq)

    virtual usb20_if vif;

    // Device address configured by usbdev_base_vseq::dut_init()
    localparam bit [6:0] DEV_ADDR = 7'h12;

    function new(string name = "usbdev_resume_link_active_vseq");
        super.new(name);
    endfunction

    // Write the full usbctrl register so enable, resume_link_active, and 
    // device_address are always controlled explicitly (no stale mirror fields)
    virtual task set_usbctrl(bit enable, bit resume_link_active = 1'b0);
        uvm_reg_data_t val = '0;
        val |= uvm_reg_data_t'(enable)             << ral.usbctrl.enable.get_lsb_pos();
        val |= uvm_reg_data_t'(resume_link_active) << ral.usbctrl.resume_link_active.get_lsb_pos();
        val |= uvm_reg_data_t'(DEV_ADDR)           << ral.usbctrl.device_address.get_lsb_pos();
        csr_wr(.ptr(ral.usbctrl), .value(val), .predict(1'b1));
    endtask : set_usbctrl

    // Read usbstat.link_state and compare against the expected state
    virtual task check_link_state(usbdev_link_state_e exp_state, string ctx);
        uvm_reg_data_t state_val;
        csr_rd(.ptr(ral.usbstat.link_state), .value(state_val));
        `DV_CHECK_EQ(state_val, exp_state, $sformatf("[%s] usbstat.link_state mismatch (got %0d, exp %s)", ctx, state_val, exp_state.name()))
    endtask : check_link_state

    // Check both the intr_state CSR bit and the physical intr_link_resume_o pin.
    virtual task check_resume_intr(bit exp_val, string ctx);
        uvm_reg_data_t intr_val;
        csr_rd(.ptr(ral.intr_state), .value(intr_val));
        `DV_CHECK_EQ(intr_val[IntrLinkResume], exp_val,
                    $sformatf("[%s] intr_state[IntrLinkResume] mismatch", ctx))
        `DV_CHECK_EQ(cfg.intr_vif.pins[IntrLinkResume], exp_val,
                    $sformatf("[%s] intr_vif.pins[IntrLinkResume] mismatch", ctx))
    endtask : check_resume_intr

    // Drive USB Resume Signaling (sustained K for duration_us, then LS EOP + J).
    virtual task send_resume_signaling(int unsigned duration_us = 20_000);
        usb_transaction resume_req;
        `uvm_info(get_type_name(),
                $sformatf("Sending Resume Signaling for %0d us", duration_us), UVM_LOW)
        `uvm_do_on_with(resume_req, p_sequencer.usb20_sequencer_h, {
        kind      == usb_transaction::USB_ITEM_RESUME;
        resume_us == duration_us;
        })
    endtask : send_resume_signaling

    // Send a single SOF packet with the given 11-bit frame number.
    virtual task send_sof_packet(bit [10:0] frame);
        usb_transaction sof_req;
        `uvm_do_on_with(sof_req, p_sequencer.usb20_sequencer_h, {
        kind      == usb_transaction::USB_ITEM_NORMAL;
        pid       == usb_transaction::PID_SOF;
        frame_num == frame;
        data.size() == 0;
        dir_in    == 1'b0;
        })
    endtask : send_sof_packet

    virtual task body();
        // Obtain the USB physical interface handle
        if (!uvm_config_db#(virtual usb20_if)::get(null, "*", "vif", vif)) begin
            `uvm_fatal(get_type_name(), "Failed to get virtual usb20_if from config_db")
        end

        // Clear any pending Link Resume interrupt and enable it so we can
        // observe both intr_state and the physical interrupt pin.
        csr_wr(.ptr(ral.intr_state),  .value(32'h1 << IntrLinkResume));
        csr_wr(.ptr(ral.intr_enable), .value(32'h1 << IntrLinkResume));

        // Phase 1: Disconnect VBUS & Pull-Up + Negative Tests in LinkDisconnected
        `uvm_info(get_type_name(), "=== Phase 1: Disconnect & Negative Checks (LinkDisconnected) ===", UVM_LOW)

        // 1. Disconnect VBUS and remove pull-up (dut_init enabled pull-up).
        vif.drive_vbus = 1'b0;
        set_usbctrl(.enable(1'b0), .resume_link_active(1'b0));
        // Wait for 2-flop CDC + 6-cycle pwr_sense filter + FSM update
        cfg.clk_rst_vif.wait_clks(12);

        check_link_state(LinkDisconnected, "Phase1_Vbus0_En0");
        check_resume_intr(1'b0,            "Phase1_Vbus0_En0");

        // 2. Negative Test B1: pulse resume_link_active while VBUS=0, enable=0 -> must be ignored
        set_usbctrl(.enable(1'b0), .resume_link_active(1'b1));
        cfg.clk_rst_vif.wait_clks(4);

        check_link_state(LinkDisconnected, "Phase1_NegB1_Vbus0_En0");
        check_resume_intr(1'b0,            "Phase1_NegB1_Vbus0_En0");

        // 3. Restore VBUS after a delay (visibility in waveforms), keeping pull-up off.
        cfg.clk_rst_vif.wait_clks(1000);
        vif.drive_vbus = 1'b1;
        cfg.clk_rst_vif.wait_clks(12);

        check_link_state(LinkDisconnected, "Phase1_Vbus1_En0");
        check_resume_intr(1'b0,            "Phase1_Vbus1_En0");

        // 4. Negative Test B2: pulse resume_link_active while VBUS=1, enable=0 -> must be ignored
        set_usbctrl(.enable(1'b0), .resume_link_active(1'b1));
        cfg.clk_rst_vif.wait_clks(4);

        check_link_state(LinkDisconnected, "Phase1_NegB2_Vbus1_En0");
        check_resume_intr(1'b0,            "Phase1_NegB2_Vbus1_En0");

        // Phase 2: Core Flow (LinkPowered -> LinkResuming -> LinkActiveNoSOF)
        //          + IntrLinkResume Timing & Pin Verification
        `uvm_info(get_type_name(), "=== Phase 2: Resume Signaling & resume_link_active ===", UVM_LOW)

        // When returning from Deep Sleep, the host is already driving Resume
        // Signaling (20 ms K + LS EOP + J) while SW brings usbdev back up.
        fork
            begin : resume_signaling
                send_resume_signaling(20_000);
            end

            begin : sw_resume_seq
                // 1. Wait 200 clocks into K signaling; pull-up is still 0, so
                //    link must remain LinkDisconnected.
                cfg.clk_rst_vif.wait_clks(200);
                check_link_state(LinkDisconnected, "Phase2_DuringK_En0");
                check_resume_intr(1'b0,            "Phase2_DuringK_En0");

                // 2. Assert pull-up (enable=1) -> DUT moves to LinkPowered.
                set_usbctrl(.enable(1'b1), .resume_link_active(1'b0));
                cfg.clk_rst_vif.wait_clks(8);
                check_link_state(LinkPowered,      "Phase2_Powered");
                check_resume_intr(1'b0,            "Phase2_Powered");

                // 3. Pulse resume_link_active -> DUT jumps to LinkResuming.
                //    IntrLinkResume must NOT assert yet (bus is still in K).
                set_usbctrl(.enable(1'b1), .resume_link_active(1'b1));
                cfg.clk_rst_vif.wait_clks(4);
                check_link_state(LinkResuming,     "Phase2_Resuming_Early");
                check_resume_intr(1'b0,            "Phase2_Resuming_Early");

                // 4. Stay inside K signaling (~104 us) and confirm DUT stays
                //    parked in LinkResuming with no premature interrupt.
                cfg.clk_rst_vif.wait_clks(5000);
                check_link_state(LinkResuming,     "Phase2_Resuming_MidK");
                check_resume_intr(1'b0,            "Phase2_Resuming_MidK");
            end
        join

        // Resume Signaling has finished (LS EOP + J idle received).
        // DUT must have moved to LinkActiveNoSOF and raised IntrLinkResume.
        cfg.clk_rst_vif.wait_clks(8);
        check_link_state(LinkActiveNoSOF, "Phase2_ActiveNoSOF");
        check_resume_intr(1'b1,           "Phase2_ActiveNoSOF_IntrAsserted");

        // Clear IntrLinkResume (write-1-to-clear) and verify it deasserts cleanly.
        csr_wr(.ptr(ral.intr_state), .value(32'h1 << IntrLinkResume));
        cfg.clk_rst_vif.wait_clks(2);
        check_resume_intr(1'b0, "Phase2_IntrCleared");
        
        // Phase 3: Negative Checks in Active States 
        //          + Post-Resume SOF & OUT Packet Check 
        `uvm_info(get_type_name(), "=== Phase 3: Negative Checks (Active) & Post-Resume Traffic ===", UVM_LOW)

        // 1. Negative Test B3: pulse resume_link_active in LinkActiveNoSOF -> must be ignored
        set_usbctrl(.enable(1'b1), .resume_link_active(1'b1));
        cfg.clk_rst_vif.wait_clks(4);
        check_link_state(LinkActiveNoSOF, "Phase3_NegB3_ActiveNoSOF");
        check_resume_intr(1'b0,           "Phase3_NegB3_ActiveNoSOF");

        // 2. Send an SOF packet -> DUT must transition LinkActiveNoSOF -> LinkActive
        //    and latch the frame number in usbstat.frame.
        begin
            localparam bit [10:0] TEST_FRAME = 11'h2A5;
            uvm_reg_data_t frame_val;

            send_sof_packet(TEST_FRAME);
            cfg.clk_rst_vif.wait_clks(8);

            check_link_state(LinkActive, "Phase3_ActiveAfterSOF");
            csr_rd(.ptr(ral.usbstat.frame), .value(frame_val));
            `DV_CHECK_EQ(frame_val, TEST_FRAME,
                         "[Phase3_ActiveAfterSOF] usbstat.frame did not update after SOF")
        end

        // 3. Negative Test B4: pulse resume_link_active in LinkActive -> must be ignored
        set_usbctrl(.enable(1'b1), .resume_link_active(1'b1));
        cfg.clk_rst_vif.wait_clks(4);
        check_link_state(LinkActive, "Phase3_NegB4_Active");
        check_resume_intr(1'b0,      "Phase3_NegB4_Active");

        // 4. Send a real OUT transaction to EP 0 to verify the protocol engine
        //    is fully operational after resuming via resume_link_active.
        begin
            localparam bit [4:0] OUT_BUF = 5'd3;
            usb_transaction      req, usb_rsp;
            uvm_sequence_item    rsp_base;
            uvm_reg_data_t       rxfifo_val;

            // Enable OUT reception on EP 0 and provide an available OUT buffer.
            csr_wr(.ptr(ral.rxenable_out), .value(32'h1));
            csr_wr(.ptr(ral.avoutbuffer),  .value(OUT_BUF));

            // OUT token to DEV_ADDR, EP 0
            `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
                kind == usb_transaction::USB_ITEM_NORMAL;
                pid  == usb_transaction::PID_OUT;
                addr == DEV_ADDR;
                endp == 4'h0;
            })

            // DATA0 packet (initial toggle after reset is 0), expecting ACK
            req = usb_transaction::type_id::create("req");
            start_item(req, -1, p_sequencer.usb20_sequencer_h);
            `DV_CHECK_RANDOMIZE_WITH_FATAL(req,
                req.kind == usb_transaction::USB_ITEM_NORMAL;
                req.pid  == usb_transaction::PID_DATA0;
            )
            req.want_rsp = 1'b1;
            finish_item(req);

            get_response(rsp_base);
            `DV_CHECK_FATAL($cast(usb_rsp, rsp_base), "Failed to cast USB response")
            `DV_CHECK_EQ(usb_rsp.no_response, 1'b0,
                         "[Phase3_PostResumeOUT] DUT did not respond to OUT DATA0")
            `DV_CHECK_EQ(usb_rsp.pid, usb_transaction::PID_ACK,
                         $sformatf("[Phase3_PostResumeOUT] Expected ACK, got %s",
                                   usb_rsp.pid.name()))

            // Wait for RX FIFO to become non-empty, pop it, and verify metadata.
            csr_spinwait(.ptr(ral.usbstat.rx_empty), .exp_data(1'b0));
            csr_rd(.ptr(ral.rxfifo), .value(rxfifo_val));
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.buffer, rxfifo_val), OUT_BUF,
                         "[Phase3_PostResumeOUT] rxfifo.buffer mismatch")
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.ep, rxfifo_val), 4'h0,
                         "[Phase3_PostResumeOUT] rxfifo.ep mismatch")
            `DV_CHECK_EQ(get_field_val(ral.rxfifo.size, rxfifo_val), req.data.size(),
                         "[Phase3_PostResumeOUT] rxfifo.size mismatch")
        end

        // Disable interrupts before finishing
        csr_wr(.ptr(ral.intr_enable), .value(32'h0));

        `uvm_info(get_type_name(), "usbdev_resume_link_active_vseq PASSED!", UVM_LOW)
    endtask : body

endclass : usbdev_resume_link_active_vseq