class usbdev_enable_vseq extends usbdev_base_vseq;
    `uvm_object_utils(usbdev_enable_vseq)

    virtual usb20_if vif;

    function new(string name = "usbdev_enable_vseq");
        super.new(name);
    endfunction

    // Skip usbdev_base_vseq::dut_init() because it 
    // automatically sets usbctrl.enable = 1._
    // Instead, we disable automatic dut_init and apply
    // a clean HARD reset ourselves

    virtual task pre_start();

        do_dut_init = 1'b0;

        super.pre_start();

        if(!uvm_config_db#(virtual usb20_if)::get(null, "*", "vif", vif)) 
        begin
            `uvm_fatal(get_type_name(), "Failed to get virtual usb20_if from config_db")
        end

        apply_reset("HARD");
        post_apply_reset("HARD");
        #1ps;
    endtask

    // Checks both the direct DUT pullup outputs and 
    // the AON-routed interface signals
    virtual task check_pullups(bit exp_dp, bit exp_dn, string ctx);

        uvm_hdl_data_t dp_pullup_val, dn_pullup_val;
        bit            ok;

        ok = uvm_hdl_read("tb.dut.usb_dp_pullup_o", dp_pullup_val);
        `DV_CHECK_EQ(ok, 1'b1, "Failed to read tb.dut.usb_dp_pullup_o")

        ok = uvm_hdl_read("tb.dut.usb_dn_pullup_o", dn_pullup_val);
        `DV_CHECK_EQ(ok, 1'b1, "Failed to read tb.dut.usb_dn_pullup_o")

        `DV_CHECK_EQ(dp_pullup_val[0], exp_dp, $sformatf("[%s] dut.usb_dp_pullup_o mismatch", ctx))
        `DV_CHECK_EQ(dn_pullup_val[0], exp_dn, $sformatf("[%s] dut.usb_dn_pullup_o mismatch", ctx))
        
        // Also check the external pullup signals after usbdev_aon_wake pass through
        `DV_CHECK_EQ(vif.usb_dp_pullup_en_o, exp_dp, $sformatf("[%s] vif.usb_dp_pullup_en_o mismatch", ctx))
        `DV_CHECK_EQ(vif.usb_dn_pullup_en_o, exp_dn, $sformatf("[%s] vif.usb_dn_pullup_en_o mismatch", ctx))
    endtask : check_pullups
    
    // Verifies that usbctrl.enable gates FIFO-empty status/interrupts (assuming empty FIFOs)
    virtual task check_fifo_empty_gating(bit exp_active, string ctx);

        uvm_reg_data_t stat, intr;

        csr_rd(.ptr(ral.usbstat),    .value(stat));
        csr_rd(.ptr(ral.intr_state), .value(intr));


        `DV_CHECK_EQ(get_field_val(ral.usbstat.rx_empty, stat), exp_active, $sformatf("[%s] usbstat.rx_empty mismatch", ctx))
        `DV_CHECK_EQ(get_field_val(ral.intr_state.av_out_empty, intr), exp_active, $sformatf("[%s] intr_state.av_out_empty mismatch", ctx))
        `DV_CHECK_EQ(get_field_val(ral.intr_state.av_setup_empty, intr), exp_active, $sformatf("[%s] intr_state.av_setup_empty mismatch", ctx))
    endtask : check_fifo_empty_gating

    virtual task body();
        uvm_reg_data_t rd_val;
        bit [6:0] rand_dev_addr;

        `uvm_info(get_type_name(), " === Phase 1: Reset / Disabled baseline ===", UVM_LOW)

        // 1. Assert VBUS and wait for the 2-flop CDC + 6-cycle pwr_sense filter + FSM
        vif.drive_vbus = 1'b1;
        cfg.clk_rst_vif.wait_clks(12);

        // 2. Spec requirement: verify phy_config.pinflip is NOT set (and pin override is off)
        cfg.m_usb20_agent_cfg.pinflip = 1'b0;
        csr_rd(.ptr(ral.phy_config.pinflip), .value(rd_val));
        `DV_CHECK_EQ(rd_val, 1'b0, "[Phase 1] phy_config.pinflip should be 0 after reset")

        csr_rd(.ptr(ral.phy_pins_drive.en), .value(rd_val));
        `DV_CHECK_EQ(rd_val, 1'b0, "[Phase 1] phy_pins drive.en should be 0 after reset")

        // 3. Verify usbctrl.enable starts at 0
        csr_rd(.ptr(ral.usbctrl.enable), .value(rd_val));
        `DV_CHECK_EQ(rd_val, 1'b0, "[Phase 1] usbctrl.enable should be 0 after reset")
        
        // 4. Verify VBUS is seen by DUT, yet link stays LinkDisconnected while enable == 0
        csr_rd(.ptr(ral.usbstat), .value(rd_val));
        `DV_CHECK_EQ(get_field_val(ral.usbstat.sense, rd_val), 1'b1, "[Phase 1] usbstat.sense should be 1 with VBUS asserted")
        `DV_CHECK_EQ(get_field_val(ral.usbstat.link_state, rd_val), LinkDisconnected, "[Phase 1] link_state should be LinkDisconnected while enable == 0")

        // 5. Neither pullup may be asserted, and FIFO-empty status/interrupts must be gated off
        check_pullups(.exp_dp(1'b0), .exp_dn(1'b0), .ctx("Phase1_ResetDisabled"));
        check_fifo_empty_gating(.exp_active(1'b0), .ctx("Phase1_ResetDisabled"));

        `uvm_info(get_type_name(), "=== Phase 2: VBUS=0 & enable=1 Back-Powering Gating ===", UVM_LOW)

        // 1. Remove VBUS and wait for the 2-flop CDC + 6-cycle pwr_sense filter to reflect VBUS = 0.
        vif.drive_vbus = 1'b0;
        cfg.clk_rst_vif.wait_clks(12);

        csr_rd(.ptr(ral.usbstat.sense), .value(rd_val));
        `DV_CHECK_EQ(rd_val, 1'b0, "[Phase2] usbstat.sense should be 0 when VBUS is removed")

        // 2. Set usbctrl.enable = 1 while VBUS is absent.
        csr_wr(.ptr(ral.usbctrl), .value(uvm_reg_data_t'(1'b1) << ral.usbctrl.enable.get_lsb_pos()), .predict(1'b1));
        cfg.clk_rst_vif.wait_clks(4);

        // 3. Pull-up MUST remain 0 (no back-powering when VBUS = 0) and link stays LinkDisconnected.
        check_pullups(.exp_dp(1'b0), .exp_dn(1'b0), .ctx("Phase2_Enable1_Vbus0"));

        csr_rd(.ptr(ral.usbstat.link_state), .value(rd_val));
        `DV_CHECK_EQ(rd_val, LinkDisconnected, "[Phase2] link_state should remain LinkDisconnected while VBUS == 0")

        // 4. FIFO-empty signals depend only on usbctrl.enable (not VBUS), so they must now be 1.
        check_fifo_empty_gating(.exp_active(1'b1), .ctx("Phase2_Enable1_Vbus0"));

        // 5. Assert VBUS while enable is already 1 -> pull-up & link_state update after CDC + 6-cycle filter.
        vif.drive_vbus = 1'b1;
        cfg.clk_rst_vif.wait_clks(12);

        csr_rd(.ptr(ral.usbstat), .value(rd_val));
        `DV_CHECK_EQ(get_field_val(ral.usbstat.sense, rd_val), 1'b1, "[Phase2] usbstat.sense should be 1 after VBUS returns")
        `DV_CHECK_EQ(get_field_val(ral.usbstat.link_state, rd_val), LinkPowered, "[Phase2] link_state should transition to LinkPowered when VBUS returns")
        check_pullups(.exp_dp(1'b1), .exp_dn(1'b0), .ctx("Phase2_Enable1_Vbus1"));
        check_fifo_empty_gating(.exp_active(1'b1), .ctx("Phase2_Enable1_Vbus1"));

            `uvm_info(get_type_name(), "=== Phase 3: Software Disconnect & device_address Auto-Clear ===", UVM_LOW)

        // 1. Program a random non-zero device_address while enable == 1 and confirm it latches.
        rand_dev_addr = $urandom_range(127, 1);
        csr_wr(.ptr(ral.usbctrl),
            .value((uvm_reg_data_t'(rand_dev_addr) << ral.usbctrl.device_address.get_lsb_pos()) |
                    (uvm_reg_data_t'(1'b1)          << ral.usbctrl.enable.get_lsb_pos())),
            .predict(1'b1));

        csr_rd(.ptr(ral.usbctrl.device_address), .value(rd_val));
        `DV_CHECK_EQ(rd_val, rand_dev_addr,
                    "[Phase3] device_address did not latch while enable == 1")

        // 2. Clear enable = 0 while keeping rand_dev_addr in the write data!
        //    This proves hardware (clr_devaddr_o = ~connect_en_i) clears device_address, not SW.
        csr_wr(.ptr(ral.usbctrl),
            .value((uvm_reg_data_t'(rand_dev_addr) << ral.usbctrl.device_address.get_lsb_pos()) |
                    (uvm_reg_data_t'(1'b0)          << ral.usbctrl.enable.get_lsb_pos())),
            .predict(1'b1));
        cfg.clk_rst_vif.wait_clks(4);

        // 3. Verify enable == 0 and device_address was auto-cleared to 0 by hardware.
        csr_rd(.ptr(ral.usbctrl), .value(rd_val));
        `DV_CHECK_EQ(get_field_val(ral.usbctrl.enable, rd_val), 1'b0,
                    "[Phase3] usbctrl.enable should be 0 after disconnect")
        `DV_CHECK_EQ(get_field_val(ral.usbctrl.device_address, rd_val), 7'h0,
                    "[Phase3] usbctrl.device_address should auto-clear to 0 when enable == 0")

        // 4. Verify pull-up drops, link returns to LinkDisconnected, and FIFO-empty gates off.
        check_pullups(.exp_dp(1'b0), .exp_dn(1'b0), .ctx("Phase3_SwDisconnect"));

        csr_rd(.ptr(ral.usbstat.link_state), .value(rd_val));
        `DV_CHECK_EQ(rd_val, LinkDisconnected,
                    "[Phase3] link_state should return to LinkDisconnected on disable")

        check_fifo_empty_gating(.exp_active(1'b0), .ctx("Phase3_SwDisconnect"));

        `uvm_info(get_type_name(), "=== Phase 4: Standard Spec Path (VBUS=1, pinflip=0, enable 0->1) ===", UVM_LOW)

        // 1. Re-confirm pinflip == 0 and VBUS == 1, then set usbctrl.enable = 1.
        csr_rd(.ptr(ral.phy_config.pinflip), .value(rd_val));
        `DV_CHECK_EQ(rd_val, 1'b0, "[Phase4] phy_config.pinflip must remain 0")

        csr_wr(.ptr(ral.usbctrl),
            .value(uvm_reg_data_t'(1'b1) << ral.usbctrl.enable.get_lsb_pos()),
            .predict(1'b1));
        cfg.clk_rst_vif.wait_clks(4);

        // 2. Verify usb_dp_pullup_o goes high (usb_dn_pullup_o stays low), link is Powered,
        //    and FIFO-empty gating is active again.
        check_pullups(.exp_dp(1'b1), .exp_dn(1'b0), .ctx("Phase4_FinalEnable"));

        csr_rd(.ptr(ral.usbstat.link_state), .value(rd_val));
        `DV_CHECK_EQ(rd_val, LinkPowered,
                    "[Phase4] link_state should be LinkPowered after re-enabling")

        check_fifo_empty_gating(.exp_active(1'b1), .ctx("Phase4_FinalEnable"));

        `uvm_info(get_type_name(), "usbdev_enable_vseq PASSED!", UVM_LOW)
    endtask : body




endclass : usbdev_enable_vseq

















