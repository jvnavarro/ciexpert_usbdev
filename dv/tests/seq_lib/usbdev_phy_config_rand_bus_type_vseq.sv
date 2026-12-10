class usbdev_phy_config_rand_bus_type_vseq extends usbdev_smoke_vseq;
    `uvm_object_utils(usbdev_phy_config_rand_bus_type_vseq)

    bit phy_pinflip;
    bit phy_use_diff_rcvr;
    bit phy_tx_use_d_se0;

    function new(string name = "usbdev_phy_config_rand_bus_type_vseq");
        super.new(name);
    endfunction

    virtual task post_start();
        if (cfg != null && cfg.m_usb20_agent_cfg != null) begin 
            cfg.m_usb20_agent_cfg.pinflip = 1'b0;
        end
        super.post_start();
    endtask

    virtual task body();
        // All 8 combinations of {pinflip, use_diff_rcvr, tx_use_d_se0} in randomized order
        bit [2:0] bus_modes[8] = '{3'd0, 3'd1, 3'd2, 3'd3, 3'd4, 3'd5, 3'd6, 3'd7};
        bus_modes.shuffle();
        
        foreach (bus_modes[i]) begin
            {phy_pinflip, phy_use_diff_rcvr, phy_tx_use_d_se0} = bus_modes[i];
            `uvm_info(get_type_name(), 
                      $sformatf("=== Mode %0d/8: pinflip=%0b use_diff_rcvr=%0b tx_use_d_se0=%0b ===",
                      i + 1, phy_pinflip, phy_use_diff_rcvr, phy_tx_use_d_se0), 
                      UVM_LOW)
        // Runs our overridden configure_and_connect(), then SETUP, OUT, and IN
        super.body();

        // Clear sticky W1C (Write-1-to-Clear) status bits before the next iteration
        csr_wr(.ptr(ral.in_sent[0]), .value(1'b1 << ep));
        csr_wr(.ptr(ral.intr_state.pkt_received), .value(1'b1));
        end

    endtask

    virtual task configure_and_connect();
        uvm_hdl_data_t dp_pullup_val, dn_pullup_val;
        uvm_hdl_data_t rx_en_val, tx_d_se0_val;

        // 1. Disconnect the controller before changing PHY configuration
        csr_wr(.ptr(ral.usbctrl.enable), .value(1'b0));

        // 2. Program the selected bus configuration into phy_config
        ral.phy_config.pinflip.set(phy_pinflip);
        ral.phy_config.use_diff_rcvr.set(phy_use_diff_rcvr);
        ral.phy_config.tx_use_d_se0.set(phy_tx_use_d_se0);
        csr_wr(.ptr(ral.phy_config), .value(ral.phy_config.get()));

        // 3. Synchronize agent pinflip setting and let CDC synchronizers settle
        cfg.m_usb20_agent_cfg.pinflip = phy_pinflip;
        cfg.clk_rst_vif.wait_clks(5);

        // 4. Enable endpoint and supply available SETUP/OUT buffers
        csr_wr(.ptr(ral.ep_out_enable[0]),  .value(1'b1 << ep));
        csr_wr(.ptr(ral.ep_in_enable[0]),   .value(1'b1 << ep));
        csr_wr(.ptr(ral.rxenable_setup[0]), .value(1'b1 << ep));
        csr_wr(.ptr(ral.rxenable_out),      .value(1'b1 << ep));

        csr_wr(.ptr(ral.avsetupbuffer), .value(setup_buf));
        csr_wr(.ptr(ral.avoutbuffer),   .value(out_buf));

        // 5. Connect the device
        csr_wr(.ptr(ral.usbctrl.enable), .value(1'b1));

        // 6. Wait for the expected pullup (D- when pinflip = 1, D+ when pinflip = 0)
        do begin
            cfg.clk_rst_vif.wait_clks(1);
            void'(uvm_hdl_read("tb.dut.usb_dp_pullup_o", dp_pullup_val));
            void'(uvm_hdl_read("tb.dut.usb_dn_pullup_o", dn_pullup_val));

        end while (phy_pinflip ? (dn_pullup_val[0] !== 1'b1) : (dp_pullup_val[0] !== 1'b1));

        `DV_CHECK_EQ(dp_pullup_val[0], ~phy_pinflip, "Unexpected usb_dp_pullup_o state")
        `DV_CHECK_EQ(dn_pullup_val[0], phy_pinflip, "Unexpected usb_dn_pullup_o state")

        // 7. Verify PHY control outputs match the programmed mode
        void'(uvm_hdl_read("tb.dut.usb_rx_enable_o", rx_en_val));
        void'(uvm_hdl_read("tb.dut.usb_tx_use_d_se0_o", tx_d_se0_val));
        `DV_CHECK_EQ(rx_en_val[0], phy_use_diff_rcvr, "usb_rx_enable_o missmatch")
        `DV_CHECK_EQ(tx_d_se0_val[0], phy_tx_use_d_se0, "usb_tx_use_d_se0_o missmatch")

        // 8. Host bus reset -> LinkActiveNoSOF (also resets data toggles)
        `uvm_do_on_with(req, p_sequencer.usb20_sequencer_h, {
            kind == usb_transaction::USB_ITEM_BUS_RESET;
        })
        csr_spinwait(.ptr(ral.usbstat.link_state), .exp_data(LinkActiveNoSOF));
    endtask
endclass : usbdev_phy_config_rand_bus_type_vseq